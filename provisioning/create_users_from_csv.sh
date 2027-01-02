#!/bin/bash
# Reads a CSV file (username,password) and provisions user accounts safely.
set -uo pipefail

usage() {
  cat <<EOF
Usage: $0 [--admin] <csv_file>

Options:
  --admin, --sudo  Add created users to the system admin group (sudo or wheel)
  -h, --help       Show this help message and exit

CSV format:
  username,password (optional header row is skipped automatically)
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
    echo "Invalid username '$USERNAME'. Please use only letters, numbers, and underscores." >&2
    return 1
  fi

  # Check if the password is strong enough
  if [[ ${#PASSWORD} -lt 8 ]]; then
    echo "Password for '$USERNAME' is too short. Please use a password with at least 8 characters." >&2
    return 1
  fi
}

# Main script
GRANT_ADMIN=false
CSV_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --admin | --sudo)
      GRANT_ADMIN=true
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$CSV_FILE" ]]; then
        echo "Error: Too many arguments." >&2
        usage >&2
        exit 1
      fi
      CSV_FILE=$1
      shift
      ;;
  esac
done

if [[ -z "$CSV_FILE" && $# -eq 1 ]]; then
  CSV_FILE=$1
elif [[ $# -gt 0 ]]; then
  echo "Error: Too many arguments." >&2
  usage >&2
  exit 1
fi

if [[ -z "$CSV_FILE" ]]; then
  usage >&2
  exit 1
fi

if [[ ! -f "$CSV_FILE" ]]; then
  echo "Error: CSV file not found: $CSV_FILE" >&2
  exit 1
fi

require_mkpasswd

ADMIN_GROUP=""
if [[ "$GRANT_ADMIN" == "true" ]]; then
  if ! ADMIN_GROUP=$(detect_admin_group); then
    echo "Error: Could not find 'sudo' or 'wheel' group on this system." >&2
    exit 1
  fi
fi

FIRST_NON_EMPTY=true
FAILED=0

while IFS= read -r LINE || [[ -n "$LINE" ]]; do
  # Strip trailing CR from CRLF files
  LINE=${LINE%$'\r'}

  # Skip blank or whitespace-only lines
  [[ -z "${LINE//[[:space:]]/}" ]] && continue

  # Split on first comma
  IFS=, read -r USERNAME PASSWORD _ <<<"$LINE"

  # Skip optional CSV header row on the first non-empty line
  if [[ "$FIRST_NON_EMPTY" == "true" ]]; then
    FIRST_NON_EMPTY=false
    if [[ "${USERNAME,,}" == "username" && "${PASSWORD,,}" == "password" ]]; then
      continue
    fi
  fi

  # Validate input
  if ! validate_input "$USERNAME" "$PASSWORD"; then
    echo "Error: Skipping invalid entry for '$USERNAME'." >&2
    FAILED=$((FAILED + 1))
    continue
  fi

  # Create the new user
  if ! create_user "$USERNAME" "$PASSWORD" "$GRANT_ADMIN" "$ADMIN_GROUP"; then
    echo "Error: Failed to create user $USERNAME." >&2
    FAILED=$((FAILED + 1))
    continue
  fi

  echo "User $USERNAME created successfully."
done <"$CSV_FILE"

if [[ "$FAILED" -gt 0 ]]; then
  echo "Completed with $FAILED failure(s)." >&2
  exit 1
fi
