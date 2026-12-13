#!/bin/bash

# Report whether a variable is set, including when it is set to the empty
# string. `declare -p` is the portable presence test: an unset variable is
# simply not declared.
secret_is_set() {
  declare -p "$1" >/dev/null 2>&1
}

# Render a path for a one-line diagnostic: escape backslash-sensitive control
# characters and single quotes so the message never spans lines.
escape_secret_path() {
  local input="$1"
  local char=""
  local code=""
  local result=""
  local i=0

  for (( i = 0; i < ${#input}; i++ )); do
    char="${input:i:1}"
    case "$char" in
      "'") result="${result}\\'" ;;
      [[:cntrl:]])
        printf -v code '\\x%02x' "'${char}"
        result="${result}${code}"
        ;;
      *) result="${result}${char}" ;;
    esac
  done

  printf '%s' "$result"
}

# Print the secret file's value on stdout and use the exit status to say what
# went wrong: 2 missing path or component, 3 not a readable regular file,
# 4 empty after removing trailing LF bytes, 5 contains a NUL byte. Raw reader
# exceptions are suppressed so nothing else reaches stdout or stderr.
read_secret_file() {
  python3 - "$1" <<'PY'
import errno
import os
import stat
import sys

path = sys.argv[1]

try:
    info = os.stat(path)
except OSError as error:
    sys.exit(2 if error.errno in (errno.ENOENT, errno.ENOTDIR) else 3)

if not stat.S_ISREG(info.st_mode):
    sys.exit(3)

try:
    with open(path, "rb") as handle:
        data = handle.read()
except OSError:
    sys.exit(3)

data = data.rstrip(b"\n")
if not data:
    sys.exit(4)
if b"\x00" in data:
    sys.exit(5)

sys.stdout.buffer.write(data)
PY
}

# Resolve <NAME>_FILE into <NAME> before any consumer reads it. Presence
# includes a variable set to the empty string, an unset companion keeps the
# direct value, and every declared file error is fatal. The caller sources this
# file, so the first refusal exits the startup script.
resolve_secret_file() {
  local name="$1"
  local companion="${name}_FILE"
  local path=""
  local escaped=""
  local value=""
  local status=0

  if secret_is_set "$name" && secret_is_set "$companion"; then
    escaped=$(escape_secret_path "${!companion}")
    echo "[ERROR] ${name} and ${companion} are both set (path: '${escaped}'). Refusing to start." >&2
    exit 1
  fi

  if ! secret_is_set "$companion"; then
    return 0
  fi

  path="${!companion}"
  if [ -z "$path" ]; then
    echo "[ERROR] ${companion} path is empty (''). Refusing to start." >&2
    exit 1
  fi

  if value=$(read_secret_file "$path"); then
    status=0
  else
    status=$?
  fi

  escaped=$(escape_secret_path "$path")
  case "$status" in
    0) ;;
    2)
      echo "[ERROR] ${companion} path '${escaped}' does not exist. Refusing to start." >&2
      exit 1
      ;;
    3)
      echo "[ERROR] ${companion} path '${escaped}' is not a readable regular file. Refusing to start." >&2
      exit 1
      ;;
    4)
      echo "[ERROR] ${companion} path '${escaped}' is empty. Refusing to start." >&2
      exit 1
      ;;
    5)
      echo "[ERROR] ${companion} path '${escaped}' contains a NUL byte. Refusing to start." >&2
      exit 1
      ;;
    *)
      echo "[ERROR] ${companion} path '${escaped}' could not be read (status ${status}). Refusing to start." >&2
      exit 1
      ;;
  esac

  printf -v "$name" '%s' "$value"
  export "${name}"
  unset "$companion"
}

# Refuse to start when a required value is absent or empty after resolution.
require_secret_value() {
  local name="$1"

  if [ -z "${!name}" ]; then
    echo "[ERROR] ${name} is unset or empty. Refusing to start." >&2
    exit 1
  fi
}

execute_scripts() {
  local script_dir="$1"
  local script_names=()

  if [[ ! -d "$script_dir" ]]; then
    return 0
  fi

  shopt -s nullglob
  script_names=("$script_dir"/*.sh)
  shopt -u nullglob

  if (( ${#script_names[@]} )); then
    echo "[PrivacyIDEA] Executing scripts in $script_dir:"

    for script_path in "${script_names[@]}"; do
      local script_name=$(basename "$script_path")
      echo ""
      echo "[PrivacyIDEA] Executing $script_name."
      echo ""
      source "$script_path" || { echo "[ERROR]: Failed to execute $script_name."; return 1; }
    done

    echo ""
  fi
}
