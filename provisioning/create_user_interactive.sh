#!/bin/bash
# Safely creates a user account, configures passwords, and optionally grants administrative privileges.
set -uo pipefail

usage() {
  cat <<EOF
Usage: $0

Interactively creates a local user account, hashes the password via mkpasswd,
and optionally adds the user to the system admin group (sudo or wheel).

Options:
  -h, --help  Show this help message and exit
EOF
}

detect_admin_group() {
  if getent group sudo >/dev/null 2>&1; then
    echo "sudo"
  elif getent group wheel >/dev/null 2>&1; then
    echo "wheel"
  else
    return 1
  fi
}

require_mkpasswd() {
  if ! command -v mkpasswd >/dev/null 2>&1; then
    echo "Error: mkpasswd is required but not installed." >&2
    echo "Install it with: sudo apt install whois (Debian/Ubuntu) or sudo dnf install mkpasswd (RHEL/Fedora)." >&2
    exit 1
  fi
}

# Function to create a new user
create_user() {
  local USERNAME=$1
  local PASSWORD=$2
  local GRANT_ADMIN=$3
  local ADMIN_GROUP=$4

  # Check if the username is already taken
  if id -u "$USERNAME" &>/dev/null; then
    echo "Username $USERNAME is already taken. Please choose a different username." >&2
    return 1
  fi

  # Hash the password using mkpasswd via stdin so it does not appear in process args
  local HASHED_PASSWORD
  if ! HASHED_PASSWORD=$(printf '%s\n' "$PASSWORD" | mkpasswd -m sha-512 --stdin) ||
    [[ -z "$HASHED_PASSWORD" || "$HASHED_PASSWORD" != \$* ]]; then
    echo "Failed to hash password for user $USERNAME." >&2
    return 1
  fi

  # Create the new user
  if ! sudo useradd -m -s /bin/bash "$USERNAME"; then
    echo "Failed to create user $USERNAME." >&2
    return 1
  fi

  # Set the password
  if ! printf '%s:%s\n' "$USERNAME" "$HASHED_PASSWORD" | sudo chpasswd -e; then
    echo "Failed to set password for user $USERNAME." >&2
    return 1
  fi

  # Add the user to the admin group only when requested
  if [[ "$GRANT_ADMIN" == "true" ]]; then
    if ! sudo usermod -aG "$ADMIN_GROUP" "$USERNAME"; then
      echo "Failed to add user $USERNAME to $ADMIN_GROUP group." >&2
      return 1
    fi
  fi
}

# Function to validate input
validate_input() {
  local USERNAME=$1
  local PASSWORD=$2

  # Check if the username is valid
  if [[ ! $USERNAME =~ ^[a-zA-Z0-9_]+$ ]]; then
    echo "Invalid username. Please use only letters, numbers, and underscores." >&2
    return 1
  fi

  # Check if the password is strong enough
  if [[ ${#PASSWORD} -lt 8 ]]; then
    echo "Password is too short. Please use a password with at least 8 characters." >&2
    return 1
  fi
}

# Function to handle errors
handle_error() {
  local MESSAGE=$1
  echo "Error: $MESSAGE" >&2
  exit 1
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
fi

require_mkpasswd

# Main script
echo "Create a new user and password:"
read -r -p "Username: " USERNAME
read -r -s -p "Password: " PASSWORD
echo ""
read -r -p "Grant admin/sudo privileges? [y/N]: " ADMIN_REPLY

GRANT_ADMIN=false
ADMIN_GROUP=""
if [[ "$ADMIN_REPLY" =~ ^[Yy]$ ]]; then
  GRANT_ADMIN=true
  if ! ADMIN_GROUP=$(detect_admin_group); then
    handle_error "Could not find 'sudo' or 'wheel' group on this system."
  fi
fi

# Validate input
if ! validate_input "$USERNAME" "$PASSWORD"; then
  handle_error "Invalid input. Please try again."
fi

# Create the new user
if ! create_user "$USERNAME" "$PASSWORD" "$GRANT_ADMIN" "$ADMIN_GROUP"; then
  handle_error "Failed to create user $USERNAME."
fi

# Print success message
echo "User $USERNAME created successfully."
