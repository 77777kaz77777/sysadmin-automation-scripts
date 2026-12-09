#!/usr/bin/env bash
# First-Boot Linux User Onboarding Utility
#
# Creates your own admin account, then retires the image's default account
# (kali, ubuntu, pi, ... = the user with UID 1000) and optionally reboots.
#
# Safe by design:
#   - sudo rights go in a drop-in under /etc/sudoers.d, checked with visudo
#     before it is installed; /etc/sudoers itself is never edited.
#   - The default account is only removed after the new account is confirmed
#     to have sudo, and only after you say yes (or pass --yes).
#   - If the default account is still logged in (e.g. you ran this from it),
#     it is locked and expired instead, and you get the command to delete it
#     after you log back in as the new user.
#
# Usage: sudo ./initial_user_onboarding.sh [options]
#   -n, --dry-run            Show what would happen, change nothing
#   -y, --yes                Don't ask for confirmation (still asks for username/password)
#   -u, --user NAME          New username (otherwise prompted)
#   -d, --default-user NAME  Account to retire (default: the user with UID 1000)
#       --keep-default       Don't touch the default account
#       --no-reboot          Don't reboot at the end
#   -h, --help               Show this help

set -Eeuo pipefail
trap 'echo "Error on line $LINENO: $BASH_COMMAND" >&2' ERR

DRY_RUN=no
ASSUME_YES=no
NEW_USER=""
DEFAULT_USER=""
KEEP_DEFAULT=no
REBOOT=ask
LOG_FILE="/var/log/user_onboarding.log"
LOCK_FILE="/run/user_onboarding.lock"

#--- Output helpers
info() { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
ok() { printf '\e[1;32m ✔\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m !\e[0m %s\n' "$*" >&2; }
die() {
  printf '\e[1;31m ✘\e[0m %s\n' "$*" >&2
  exit 1
}

# run CMD... -> runs it, or just prints it in --dry-run
run() {
  if [[ "$DRY_RUN" == yes ]]; then
    printf '   [dry-run] %s\n' "$*"
  else
    "$@"
  fi
}

# confirm "Question" -> true on yes; --yes answers yes for you
confirm() {
  [[ "$ASSUME_YES" == yes ]] && return 0
  local reply
  read -r -p "$1 [y/N]: " reply </dev/tty || return 1
  [[ "${reply,,}" == y || "${reply,,}" == yes ]]
}

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -n | --dry-run) DRY_RUN=yes ;;
    -y | --yes) ASSUME_YES=yes ;;
    -u | --user)
      NEW_USER="${2:?--user needs a name}"
      shift
      ;;
    -d | --default-user)
      DEFAULT_USER="${2:?--default-user needs a name}"
      shift
      ;;
    --keep-default) KEEP_DEFAULT=yes ;;
    --no-reboot) REBOOT=no ;;
    -h | --help)
      usage
      exit 0
      ;;
    *) die "Unknown option: $1 (see --help)" ;;
    esac
    shift
  done
}

#--- Which group gives admin rights on this distro (sudo on Debian/Ubuntu/Kali, wheel elsewhere)
admin_group() {
  local id="" like=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    id="$(. /etc/os-release && echo "${ID:-}")"
    # shellcheck disable=SC1091
    like="$(. /etc/os-release && echo "${ID_LIKE:-}")"
  fi
  case " $id $like " in
  *" debian "* | *" ubuntu "*) echo sudo ;;
  *) getent group wheel >/dev/null && echo wheel || echo sudo ;;
  esac
}

validate_username() {
  local u="$1"
  [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ||
    die "Invalid username '$u'. Use lowercase letters, digits, '_' or '-', starting with a letter or '_' (max 32)."
  ! id -u "$u" &>/dev/null || die "User '$u' already exists."
}

validate_password() {
  local p="$1"
  if [[ ${#p} -lt 8 ]]; then
    warn "Password must be at least 8 characters."
    return 1
  fi
  if [[ ! $p =~ [A-Z] || ! $p =~ [a-z] || ! $p =~ [0-9] || ! $p =~ [^a-zA-Z0-9] ]]; then
    warn "Password needs an uppercase letter, a lowercase letter, a number and a special character."
    return 1
  fi
}

ask_credentials() {
  if [[ -z "$NEW_USER" ]]; then
    read -r -p "New username: " NEW_USER </dev/tty
  fi
  validate_username "$NEW_USER"

  local p2
  while true; do
    read -r -s -p "Password: " PASSWORD </dev/tty
    echo
    validate_password "$PASSWORD" || continue
    read -r -s -p "Repeat password: " p2 </dev/tty
    echo
    [[ "$PASSWORD" == "$p2" ]] && break
    warn "Passwords don't match, try again."
  done
}

#--- 1) Create the user with sudo rights
create_user() {
  local group
  group="$(admin_group)"
  info "1) Creating '$NEW_USER' (admin group: $group)"

  run useradd -m -s /bin/bash "$NEW_USER"
  # Password goes in on stdin, so it never shows up in `ps`
  if [[ "$DRY_RUN" == yes ]]; then
    echo "   [dry-run] chpasswd <<< '$NEW_USER:********'"
  else
    printf '%s:%s\n' "$NEW_USER" "$PASSWORD" | chpasswd
  fi
  if getent group "$group" >/dev/null; then
    run usermod -aG "$group" "$NEW_USER"
  else
    warn "Group '$group' doesn't exist; relying on the sudoers drop-in only."
  fi

  # A per-user drop-in works on every distro (Arch ships with wheel commented out).
  local dropin="/etc/sudoers.d/10-$NEW_USER" tmp
  tmp="$(mktemp)"
  printf '%s ALL=(ALL:ALL) ALL\n' "$NEW_USER" >"$tmp"
  visudo -cf "$tmp" >/dev/null || {
    rm -f "$tmp"
    die "Generated sudoers rule failed visudo check."
  }
  run install -m 0440 -o root -g root "$tmp" "$dropin"
  rm -f "$tmp"
  ok "Created $NEW_USER with sudo ($dropin)"

  # Coloured prompt, added once to the new user's own .bashrc
  local rc="/home/$NEW_USER/.bashrc"
  local ps1="PS1='\\[\\e[01;32m\\]\\u@\\h\\[\\e[00m\\]:\\[\\e[01;34m\\]\\w\\[\\e[00m\\]\\\$ '"
  if [[ "$DRY_RUN" == yes ]]; then
    echo "   [dry-run] add coloured PS1 to $rc"
  elif ! grep -qsF "$ps1" "$rc"; then
    printf '\n# Added by initial_user_onboarding.sh\n%s\n' "$ps1" >>"$rc"
    chown "$NEW_USER:" "$rc"
  fi
}

#--- 2) Retire the default account
retire_default_user() {
  [[ "$KEEP_DEFAULT" == yes ]] && {
    info "2) Keeping default account (--keep-default)"
    return
  }
  [[ -n "$DEFAULT_USER" ]] || DEFAULT_USER="$(getent passwd 1000 | cut -d: -f1 || true)"
  if [[ -z "$DEFAULT_USER" || "$DEFAULT_USER" == "$NEW_USER" || "$DEFAULT_USER" == root ]]; then
    info "2) No default account to retire"
    return
  fi
  id -u "$DEFAULT_USER" &>/dev/null || {
    info "2) '$DEFAULT_USER' doesn't exist, nothing to retire"
    return
  }

  info "2) Retiring default account '$DEFAULT_USER'"

  # Never remove the old account unless the new one can definitely use sudo.
  if [[ "$DRY_RUN" != yes ]] && ! sudo -l -U "$NEW_USER" 2>/dev/null | grep -q '(ALL'; then
    warn "Can't confirm '$NEW_USER' has sudo; leaving '$DEFAULT_USER' alone."
    return
  fi

  confirm "Remove '$DEFAULT_USER' and its home folder?" || {
    info "Left '$DEFAULT_USER' in place."
    return
  }

  # Remove sudoers drop-ins that only grant this user (e.g. cloud-init, Kali)
  local f
  for f in /etc/sudoers.d/*; do
    [[ -f "$f" ]] || continue
    if grep -qE "^[[:space:]]*${DEFAULT_USER}[[:space:]]" "$f" &&
      [[ -z "$(grep -vE "^[[:space:]]*(#|$|${DEFAULT_USER}[[:space:]])" "$f" || true)" ]]; then
      run mv "$f" "/root/$(basename "$f").removed-$(date +%Y%m%d%H%M%S)"
      ok "Moved $f to /root (it only granted $DEFAULT_USER)"
    elif grep -qE "^[[:space:]]*${DEFAULT_USER}[[:space:]]" "$f"; then
      warn "$f mentions $DEFAULT_USER alongside other rules - edit it with: visudo -f $f"
    fi
  done

  if pgrep -u "$DEFAULT_USER" >/dev/null 2>&1; then
    # Still logged in: deleting now would fail or pull the rug out from under the session.
    run usermod -L -e 1 "$DEFAULT_USER"
    warn "'$DEFAULT_USER' is still logged in, so it was locked and expired instead of deleted."
    warn "After reboot, log in as '$NEW_USER' and run: sudo userdel -r $DEFAULT_USER"
  else
    run userdel -r "$DEFAULT_USER" 2>/dev/null || run userdel "$DEFAULT_USER"
    ok "Removed '$DEFAULT_USER'"
  fi
}

#--- 3) Reboot
maybe_reboot() {
  [[ "$REBOOT" == no ]] && {
    info "3) Not rebooting (--no-reboot)"
    return
  }
  if confirm "Reboot now?"; then
    run systemctl reboot
  else
    info "3) Reboot skipped - reboot when ready."
  fi
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || die "Run this as root: sudo $0"
  for c in useradd usermod chpasswd visudo; do
    command -v "$c" >/dev/null || die "Missing required command: $c"
  done

  exec 9>"$LOCK_FILE"
  flock -n 9 || die "Another onboarding run is in progress."

  [[ "$DRY_RUN" == yes ]] && info "Dry run - nothing will be changed"
  [[ "$DRY_RUN" == yes ]] || exec > >(tee -a "$LOG_FILE") 2>&1

  ask_credentials
  create_user
  retire_default_user
  unset PASSWORD
  echo
  ok "Done. Log in as '$NEW_USER' from now on."
  maybe_reboot
}

main "$@"
