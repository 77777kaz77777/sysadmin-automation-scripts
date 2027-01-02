#!/usr/bin/env python3
"""Revokes Proxmox permissions/roles from users based on a CSV mapping via SSH."""

import csv
import os
import re
import shlex
import subprocess
import sys

VMID_RE = re.compile(r"\d+")
PVE_USER_RE = re.compile(r"[A-Za-z0-9._-]+@[A-Za-z0-9._-]+")
ROLE_RE = re.compile(r"[A-Za-z0-9._-]+")
HOST_RE = re.compile(r"[A-Za-z0-9._:-]+")
SSH_USER_RE = re.compile(r"[A-Za-z0-9._-]+")
HEADER_NAMES = {"user", "username", "pve_user"}


def is_valid_vmid(vmid: str) -> bool:
    return bool(VMID_RE.fullmatch(vmid))


def is_valid_pve_user(user: str) -> bool:
    return bool(PVE_USER_RE.fullmatch(user))


def is_valid_role(role: str) -> bool:
    return bool(ROLE_RE.fullmatch(role))


def is_valid_host(host: str) -> bool:
    return bool(HOST_RE.fullmatch(host))


def is_valid_ssh_user(user: str) -> bool:
    return bool(SSH_USER_RE.fullmatch(user))


def main() -> None:
    # === Prompt for input ===
    host_list = input(
        "Enter comma-separated Proxmox IPs/hosts (e.g., 10.0.0.1,10.0.0.2): "
    ).strip()
    ssh_user = input("Enter SSH username (default: root): ").strip() or "root"
    csv_file = input("Enter path to CSV file (e.g., users_vms.csv): ").strip()

    role = "student"  # The Proxmox role to revoke

    if not is_valid_ssh_user(ssh_user):
        print(f"❌ Invalid SSH username: {ssh_user}")
        sys.exit(1)

    if not is_valid_role(role):
        print(f"❌ Invalid role: {role}")
        sys.exit(1)

    # === Check if CSV exists ===
    if not os.path.isfile(csv_file):
        print(f"❌ CSV file not found: {csv_file}")
        sys.exit(1)

    # === Parse and validate Proxmox host list ===
    proxmox_hosts = [host.strip() for host in host_list.split(",") if host.strip()]
    if not proxmox_hosts:
        print("❌ No Proxmox hosts provided.")
        sys.exit(1)

    for host in proxmox_hosts:
        if not is_valid_host(host):
            print(f"❌ Invalid host: {host}")
            sys.exit(1)

    print(f"📄 Reading CSV: {csv_file}")
    print(f"🧹 Removing VM access with role: {role}")
    print(f"🌐 Target hosts: {', '.join(proxmox_hosts)}\n")

    # === Process CSV ===
    with open(csv_file, encoding="utf-8", newline="") as csvfile:
        reader = csv.reader(csvfile)
        first_non_empty = True
        for row in reader:
            if not row or not row[0].strip():
                continue  # Skip blank lines

            pve_user = row[0].strip()
            if first_non_empty:
                first_non_empty = False
                if pve_user.lower() in HEADER_NAMES:
                    continue

            if not is_valid_pve_user(pve_user):
                print(f"❌ Skipping invalid Proxmox user: {pve_user}")
                continue

            vm_ids = [vmid.strip() for vmid in row[1:] if vmid.strip()]

            print(f"👤 Processing user: {pve_user}")

            for vmid in vm_ids:
                if not is_valid_vmid(vmid):
                    print(f"   ❌ Skipping invalid VM ID: {vmid}")
                    continue

                remote_cmd = (
                    f"pveum acl delete /vms/{shlex.quote(vmid)} "
                    f"-user {shlex.quote(pve_user)} "
                    f"--roles {shlex.quote(role)}"
                )
                for host in proxmox_hosts:
                    print(f"   🧹 Removing VM {vmid} on {host} → {pve_user}")
                    cmd = [
                        "ssh",
                        "-o",
                        "StrictHostKeyChecking=accept-new",
                        f"{ssh_user}@{host}",
                        remote_cmd,
                    ]
                    result = subprocess.run(
                        cmd, capture_output=True, text=True, check=False
                    )
                    if result.returncode == 0:
                        print("     ✔ Success")
                    else:
                        print("     ❌ Failed")
                        print("     STDERR:", result.stderr.strip())
            print("---")

    print("✅ All removals complete.")


if __name__ == "__main__":
    main()
