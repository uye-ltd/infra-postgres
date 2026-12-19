# shellcheck shell=bash
# Read only requested password keys from a local Compose .env (docker/.env, development only). Never source it as shell.
# Passwords are 32 random bytes encoded as lowercase hex, avoiding Compose/shell quoting rules.
password_file_mode() {
  local mode
  mode="$(python3 -c 'import os,sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$1")" || return 1
  case "$mode" in
    600|640) printf '%s\n' "$mode" ;;
    *) echo "$1: secret file mode must be 0600 or 0640 (got $mode)" >&2; return 1 ;;
  esac
}

load_passwords() {
  local file="$1" line key value wanted_key lineno=0
  shift
  [ -f "$file" ] || { echo "missing $file" >&2; return 1; }
  password_file_mode "$file" >/dev/null || return 1
  declare -gA PASSWORDS=()
  local -A wanted=()
  for wanted_key in "$@"; do wanted["$wanted_key"]=1; done

  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    [[ -n "${wanted[$key]:-}" ]] || continue
    value="${BASH_REMATCH[2]}"
    if [[ -v PASSWORDS[$key] ]]; then
      echo "$file:$lineno: duplicate $key" >&2
      return 1
    fi
    if [[ ! "$value" =~ ^[0-9a-f]{64}$ ]]; then
      echo "$file:$lineno: $key must contain 64 lowercase hex characters" >&2
      return 1
    fi
    PASSWORDS["$key"]="$value"
  done < "$file"
  for wanted_key in "$@"; do
    if [[ ! -v PASSWORDS[$wanted_key] ]]; then
      echo "$file: missing $wanted_key" >&2
      return 1
    fi
  done
}
