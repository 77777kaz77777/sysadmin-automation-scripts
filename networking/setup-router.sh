#!/usr/bin/env bash
# Configure NAT Router + DHCP/DNS Server (Distro-Agnostic & Modern)
#
# Turns a Linux box with two network interfaces into a router: NAT from LAN to
# WAN, a firewall that blocks unsolicited traffic from the WAN side, and
# dnsmasq handing out DHCP leases and DNS on the LAN.
#
# Usage: sudo ./setup-router.sh [options]
#   -n, --dry-run   Show the config files and commands, change nothing
#   -y, --yes       Don't prompt: use environment values or the defaults
#   -h, --help      Show this help
#
# Every prompt can be pre-answered with an environment variable:
#   WAN_IF LAN_IF LAN_IP LAN_NET DHCP_START DHCP_END DNS_SERVERS
#   ALLOW_WAN_SSH=yes   also accept SSH from the WAN side (default: no)
#
# What it writes (re-running is safe; files are only replaced when they change):
#   /etc/sysctl.d/99-router-forward.conf     IPv4 forwarding
#   /etc/router/router.nft                   firewall + NAT (own tables, other rules untouched)
#   /etc/systemd/system/router-firewall.service   loads router.nft at boot
#   /etc/dnsmasq.conf                        DHCP + DNS (original kept as dnsmasq.conf.orig)
#   LAN address via NetworkManager, systemd-networkd or ifupdown, so it survives reboots

set -Eeuo pipefail
trap 'echo "Error on line $LINENO: $BASH_COMMAND" >&2' ERR

DRY_RUN=no
ASSUME_YES=no
NFT_FILE=/etc/router/router.nft
UNIT_FILE=/etc/systemd/system/router-firewall.service
LOCK_FILE=/run/setup-router.lock

#--- Output helpers
info() { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
ok() { printf '\e[1;32m ✔\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m !\e[0m %s\n' "$*" >&2; }
die() {
  printf '\e[1;31m ✘\e[0m %s\n' "$*" >&2
  exit 1
}

run() {
  if [[ "$DRY_RUN" == yes ]]; then
    printf '   [dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -n | --dry-run) DRY_RUN=yes ;;
    -y | --yes) ASSUME_YES=yes ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "Unknown option: $1 (see --help)" ;;
    esac
    shift
  done
}

# prompt VAR "Question" "default" -> keeps an existing env value, otherwise asks
prompt() {
  local var="$1" question="$2" default="$3" reply=""
  if [[ -n "${!var:-}" ]]; then return; fi
  if [[ "$ASSUME_YES" != yes ]]; then
    read -r -p "$question [$default]: " reply </dev/tty || true
  fi
  printf -v "$var" '%s' "${reply:-$default}"
}

confirm() {
  [[ "$ASSUME_YES" == yes ]] && return 0
  local reply
  read -r -p "$1 [y/N]: " reply </dev/tty || return 1
  [[ "${reply,,}" == y || "${reply,,}" == yes ]]
}

# write_file PATH MODE <<content -> only replaces the file when the content differs
write_file() {
  local path="$1" mode="$2" tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  if [[ "$DRY_RUN" == yes ]]; then
    echo "   [dry-run] would write $path:"
    sed 's/^/     | /' "$tmp"
    rm -f "$tmp"
    return 0
  fi
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    ok "$path unchanged"
    return 1 # nothing changed
  fi
  install -D -m "$mode" "$tmp" "$path"
  rm -f "$tmp"
  ok "Wrote $path"
}

#--- Package manager
detect_pkg_manager() {
  if command -v apt-get >/dev/null; then
    PACKAGER=apt
  elif command -v dnf >/dev/null; then
    PACKAGER=dnf
  elif command -v pacman >/dev/null; then
    PACKAGER=pacman
  elif command -v zypper >/dev/null; then
    PACKAGER=zypper
  else
    die "No supported package manager found (apt, dnf, pacman, zypper)."
  fi
}

install_packages() {
  local pkgs=("$@")
  info "Installing ${pkgs[*]} with $PACKAGER"
  case "$PACKAGER" in
  apt)
    run env DEBIAN_FRONTEND=noninteractive apt-get update -y
    run env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
    ;;
  dnf) run dnf install -y "${pkgs[@]}" ;;
  # Arch doesn't support partial upgrades, so sync and upgrade together
  pacman) run pacman -Syu --needed --noconfirm "${pkgs[@]}" || die "pacman -Syu failed; fix that first." ;;
  zypper) run zypper --non-interactive install "${pkgs[@]}" ;;
  esac
}

#--- Network maths / validation
valid_ipv4() {
  local ip="$1" IFS=. o
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  for o in $ip; do ((o <= 255)) || return 1; done
}

ip_to_int() {
  local IFS=. a b c d
  read -r a b c d <<<"$1"
  echo $(((a << 24) | (b << 16) | (c << 8) | d))
}

prefix_to_mask() {
  local p="$1" mask=$((0xFFFFFFFF << (32 - $1) & 0xFFFFFFFF))
  ((p == 0)) && mask=0
  echo "$(((mask >> 24) & 255)).$(((mask >> 16) & 255)).$(((mask >> 8) & 255)).$((mask & 255))"
}

# in_subnet IP NET PREFIX
in_subnet() {
  local mask=$((0xFFFFFFFF << (32 - $3) & 0xFFFFFFFF))
  local a b
  a=$(ip_to_int "$1")
  b=$(ip_to_int "$2")
  (((a & mask) == (b & mask)))
}

gather_settings() {
  local def_wan def_lan
  def_wan="$(ip -o route show default 2>/dev/null | awk '{print $5; exit}' || true)"
  def_lan="$(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' |
    grep -vxE "lo|${def_wan:-none}" | grep -vE '^(docker|veth|br-|virbr|tailscale|wg)' | head -n1 || true)"

  prompt WAN_IF "WAN (internet) interface" "${def_wan:-eth0}"
  prompt LAN_IF "LAN (private) interface" "${def_lan:-eth1}"
  prompt LAN_NET "LAN subnet (CIDR)" "192.168.1.0/24"
  prompt LAN_IP "LAN gateway IP (this machine)" "192.168.1.1"
  prompt DHCP_START "DHCP range start" "192.168.1.10"
  prompt DHCP_END "DHCP range end" "192.168.1.100"
  prompt DNS_SERVERS "Upstream DNS servers (comma-separated)" "1.1.1.1,9.9.9.9"
  ALLOW_WAN_SSH="${ALLOW_WAN_SSH:-no}"

  # Validate before touching anything
  [[ "$WAN_IF" != "$LAN_IF" ]] || die "WAN and LAN must be different interfaces."
  local i
  for i in "$WAN_IF" "$LAN_IF"; do
    ip link show "$i" >/dev/null 2>&1 || die "Interface '$i' not found (see: ip -br link)."
  done
  [[ "$LAN_NET" =~ ^([0-9.]+)/([0-9]{1,2})$ ]] || die "LAN subnet must look like 192.168.1.0/24."
  NET_ADDR="${BASH_REMATCH[1]}"
  PREFIX="${BASH_REMATCH[2]}"
  if ! valid_ipv4 "$NET_ADDR" || ((PREFIX < 8 || PREFIX > 30)); then
    die "Bad LAN subnet: $LAN_NET"
  fi
  NETMASK="$(prefix_to_mask "$PREFIX")"
  for i in LAN_IP DHCP_START DHCP_END; do
    valid_ipv4 "${!i}" || die "$i is not a valid IPv4 address: ${!i}"
    in_subnet "${!i}" "$NET_ADDR" "$PREFIX" || die "$i (${!i}) is outside $LAN_NET"
  done
  (($(ip_to_int "$DHCP_START") <= $(ip_to_int "$DHCP_END"))) || die "DHCP start is after DHCP end."
  local lan_int s e
  lan_int="$(ip_to_int "$LAN_IP")"
  s="$(ip_to_int "$DHCP_START")"
  e="$(ip_to_int "$DHCP_END")"
  ((lan_int < s || lan_int > e)) || die "Gateway $LAN_IP is inside the DHCP range."
  for i in ${DNS_SERVERS//,/ }; do valid_ipv4 "$i" || die "Bad DNS server: $i"; done
}

#--- 1) Forwarding
setup_forwarding() {
  info "1) Enabling IPv4 forwarding"
  if write_file /etc/sysctl.d/99-router-forward.conf 0644 <<<"net.ipv4.ip_forward = 1"; then
    run sysctl -q -p /etc/sysctl.d/99-router-forward.conf
  fi
}

#--- 2) LAN address that survives a reboot
setup_lan_address() {
  info "2) Setting $LAN_IP/$PREFIX on $LAN_IF"
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    if nmcli -t -f NAME con show | grep -qx router-lan; then
      run nmcli con modify router-lan connection.interface-name "$LAN_IF" \
        ipv4.method manual ipv4.addresses "$LAN_IP/$PREFIX" ipv4.gateway "" ipv6.method disabled
    else
      run nmcli con add type ethernet con-name router-lan ifname "$LAN_IF" \
        ipv4.method manual ipv4.addresses "$LAN_IP/$PREFIX" ipv6.method disabled autoconnect yes
    fi
    run nmcli con up router-lan
  elif systemctl is-active --quiet systemd-networkd 2>/dev/null; then
    write_file "/etc/systemd/network/10-router-lan.network" 0644 <<EOF && run networkctl reload || true
[Match]
Name=$LAN_IF

[Network]
Address=$LAN_IP/$PREFIX
ConfigureWithoutCarrier=yes
EOF
    run networkctl reconfigure "$LAN_IF"
  elif [[ -d /etc/network/interfaces.d ]]; then
    write_file "/etc/network/interfaces.d/router-lan" 0644 <<EOF || true
auto $LAN_IF
iface $LAN_IF inet static
    address $LAN_IP/$PREFIX
EOF
    run ip addr replace "$LAN_IP/$PREFIX" dev "$LAN_IF"
    run ip link set "$LAN_IF" up
  else
    warn "No NetworkManager, systemd-networkd or ifupdown found: setting the address now,"
    warn "but you must make it permanent yourself."
    run ip addr replace "$LAN_IP/$PREFIX" dev "$LAN_IF"
    run ip link set "$LAN_IF" up
  fi
}

#--- 3) Firewall + NAT
setup_firewall() {
  info "3) Firewall and NAT (nftables)"
  command -v nft >/dev/null || install_packages nftables

  # Other firewall managers would fight with (or silently override) these rules.
  local fw
  for fw in firewalld ufw; do
    if systemctl is-active --quiet "$fw" 2>/dev/null; then
      warn "$fw is running and would block or override the router rules."
      confirm "Stop and disable $fw?" || die "Not continuing while $fw is active."
      run systemctl disable --now "$fw"
    fi
  done
  if grep -qs 'Modern Masquerade' /etc/nftables.conf; then
    warn "/etc/nftables.conf still has rules from an older version of this script (WAN input open)."
    warn "They no longer matter for WAN input (router.nft drops it), but you can restore the distro default."
  fi

  local ssh_rule=""
  [[ "${ALLOW_WAN_SSH,,}" == yes ]] && ssh_rule="iifname \"$WAN_IF\" tcp dport 22 accept"

  # Own tables only: the rest of the ruleset (Docker, Podman, libvirt...) is left alone.
  write_file "$NFT_FILE" 0644 <<EOF || true
#!/usr/sbin/nft -f
# Managed by setup-router.sh - re-run the script instead of editing by hand.

table inet router
delete table inet router
table inet router {
    chain input {
        type filter hook input priority filter; policy drop;
        iif "lo" accept
        ct state established,related accept
        ct state invalid drop
        iifname "$LAN_IF" accept
        meta l4proto { icmp, ipv6-icmp } accept
        # DHCP replies when the WAN side gets its own address by DHCP
        iifname "$WAN_IF" udp sport 67 udp dport 68 accept
        iifname "$WAN_IF" udp dport 546 accept
        $ssh_rule
    }

    chain forward {
        type filter hook forward priority filter; policy drop;
        ct state established,related accept
        ct state invalid drop
        iifname "$LAN_IF" oifname "$WAN_IF" accept
    }
}

table ip router_nat
delete table ip router_nat
table ip router_nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "$WAN_IF" ip saddr $LAN_NET masquerade
    }
}
EOF

  local nft_bin
  nft_bin="$(command -v nft || echo /usr/sbin/nft)"
  write_file "$UNIT_FILE" 0644 <<EOF || true
[Unit]
Description=NAT router firewall (setup-router.sh)
Wants=network-pre.target
Before=network-pre.target
After=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$nft_bin -f $NFT_FILE
ExecStop=-$nft_bin delete table inet router
ExecStop=-$nft_bin delete table ip router_nat

[Install]
WantedBy=multi-user.target
EOF

  if [[ "$DRY_RUN" != yes ]]; then
    nft -c -f "$NFT_FILE" || die "nftables rejected $NFT_FILE"
  fi
  run systemctl daemon-reload
  run systemctl enable router-firewall.service
  run systemctl restart router-firewall.service
}

#--- 4) DHCP + DNS
setup_dnsmasq() {
  info "4) DHCP and DNS (dnsmasq)"
  command -v dnsmasq >/dev/null || install_packages dnsmasq

  # Older versions of this script turned off systemd-resolved's stub, which left
  # the router itself without DNS. dnsmasq now only binds the LAN address, so undo that.
  local old=/etc/systemd/resolved.conf.d/dnsmasq.conf
  if [[ -f "$old" ]] && grep -qx 'DNSStubListener=no' "$old"; then
    run rm -f "$old"
    run systemctl try-restart systemd-resolved
    ok "Re-enabled systemd-resolved's stub listener"
  fi

  # Keep the distro's original once; never overwrite that backup on re-runs.
  if [[ -f /etc/dnsmasq.conf && ! -f /etc/dnsmasq.conf.orig ]] &&
    ! grep -qs 'Managed by setup-router.sh' /etc/dnsmasq.conf; then
    run cp -p /etc/dnsmasq.conf /etc/dnsmasq.conf.orig
  fi

  local servers="" d
  for d in ${DNS_SERVERS//,/ }; do servers+="server=$d"$'\n'; done

  local changed=yes
  write_file /etc/dnsmasq.conf 0644 <<EOF || changed=no
# Managed by setup-router.sh - original saved as /etc/dnsmasq.conf.orig

# Only serve the LAN; leaves 127.0.0.53 (systemd-resolved) and the WAN alone
interface=$LAN_IF
except-interface=lo
listen-address=$LAN_IP
# At boot the LAN address may appear after dnsmasq starts; bind-dynamic waits for it
bind-dynamic

# Upstream DNS (ignore /etc/resolv.conf)
no-resolv
${servers}
domain-needed
bogus-priv

# DHCP
dhcp-range=$DHCP_START,$DHCP_END,$NETMASK,12h
dhcp-option=option:router,$LAN_IP
dhcp-option=option:dns-server,$LAN_IP
dhcp-authoritative
dhcp-leasefile=/var/lib/misc/dnsmasq.leases

# Lease events go to the journal: journalctl -u dnsmasq
log-dhcp
EOF

  run mkdir -p /var/lib/misc
  if [[ "$DRY_RUN" != yes ]]; then
    dnsmasq --test -C /etc/dnsmasq.conf >/dev/null 2>&1 || die "dnsmasq rejected /etc/dnsmasq.conf (run: dnsmasq --test)"
  fi
  run systemctl enable dnsmasq
  if [[ "$changed" == yes ]] || ! systemctl is-active --quiet dnsmasq 2>/dev/null; then
    run systemctl restart dnsmasq
  fi
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 || "$DRY_RUN" == yes ]] || die "Run this as root: sudo $0"
  command -v ip >/dev/null || die "The 'ip' command (iproute2) is required."

  if [[ "$DRY_RUN" != yes ]]; then
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another run of this script is in progress."
  fi

  echo "============================================="
  echo "        NAT + DHCP/DNS ROUTER SETUP"
  echo "============================================="
  [[ "$DRY_RUN" == yes ]] && info "Dry run - nothing will be changed"

  detect_pkg_manager
  gather_settings

  echo
  echo "WAN: $WAN_IF   LAN: $LAN_IF ($LAN_IP/$PREFIX)   DHCP: $DHCP_START-$DHCP_END"
  echo "Upstream DNS: $DNS_SERVERS   SSH from WAN: $ALLOW_WAN_SSH"
  if ip -o -4 addr show dev "$LAN_IF" | grep -q .; then
    warn "$LAN_IF already has an address; it will be set to $LAN_IP/$PREFIX."
  fi
  confirm "Apply these settings?" || die "Cancelled."

  setup_forwarding
  setup_lan_address
  setup_firewall
  setup_dnsmasq

  echo
  if [[ "$DRY_RUN" == yes ]]; then echo "=== DRY RUN COMPLETE (nothing changed) ==="; else echo "=== SETUP COMPLETE ==="; fi
  echo "WAN link:      $WAN_IF"
  echo "LAN link:      $LAN_IF ($LAN_IP/$PREFIX)"
  echo "DHCP pool:     $DHCP_START → $DHCP_END"
  echo "Upstream DNS:  $DNS_SERVERS"
  echo "Firewall:      $NFT_FILE (WAN input blocked$([[ "${ALLOW_WAN_SSH,,}" == yes ]] && echo ', SSH allowed'))"
  echo "Leases:        /var/lib/misc/dnsmasq.leases"
  echo "============================================="
}

main "$@"
