#!/bin/bash
# reload-parameter.sh — hot-reload a single configuration parameter.

if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "Valkey CONFIG SET requires key and value; online removal is unsupported" >&2
  exit 1
fi

param_name="${1}"
param_value="${2}"
if [[ $param_value == '"'*'"' ]]; then
  param_value=${param_value#\"}
  param_value=${param_value%\"}
fi

# Convert UPPER_UNDERSCORE to lower-hyphen (Valkey config naming convention)
valkey_param=$(echo "${param_name}" | tr '[:upper:]_' '[:lower:]-')

port="${SERVICE_PORT:-6379}"
# Use 'timeout' to prevent the reconfigure action from hanging indefinitely
# if Valkey is slow or unresponsive.
cli_cmd=(timeout 30 valkey-cli --no-auth-warning -h 127.0.0.1 -p "${port}")
if [ -n "${VALKEY_DEFAULT_PASSWORD}" ]; then
  cli_cmd+=(-a "${VALKEY_DEFAULT_PASSWORD}")
fi
if [ -n "${VALKEY_CLI_TLS_ARGS}" ]; then
  # shellcheck disable=SC2206
  cli_cmd+=(${VALKEY_CLI_TLS_ARGS})
fi

# valkey-cli exits 0 even for protocol errors; capture output and check content.
# Connection failures also fail closed; the caller should retry the action.
output=$("${cli_cmd[@]}" CONFIG SET "${valkey_param}" "${param_value}" 2>&1) || {
  echo "ERROR: CONFIG SET ${valkey_param} failed" >&2
  exit 1
}
# Exit codes:
#   0 — CONFIG SET succeeded and readback confirmed the value is present.
#   2 — static/immutable parameter, silently skipped; no verify needed.
#   1 — real CONFIG SET error (invalid value, connection failure); fail closed.
case "${output}" in
  "OK")
    # Valkey normalizes units and event flags. Preserve the file reloader's
    # empty/nonempty check, including the second line of a cleared value.
    set -o pipefail
    if ! "${cli_cmd[@]}" --raw CONFIG GET "$valkey_param" 2>/dev/null |
      awk -v key="$valkey_param" -v length_requested="${#param_value}" '
        NR == 1 { matched = ($0 == key) }
        END { exit !(matched && NR == 2 && (length($0) == 0) == (length_requested == 0)) }
      '; then
      echo "ERROR: CONFIG GET ${valkey_param} verification failed" >&2
      exit 1
    fi
    ;;
  *"ERR Unknown option"*|*"not allowed"*|*"can't set"*) exit 2 ;;
  *)
    echo "ERROR: CONFIG SET ${valkey_param} failed" >&2
    exit 1
    ;;
esac
