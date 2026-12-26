#!/bin/sh
set -eu
# Reserve the original stderr for sanitized diagnostics only.
exec 3>&2 2>/dev/null

paramName=""

emit_diag() {
  if [ -n "$paramName" ]; then
    printf '%s: %s\n' "$paramName" "$1" >&3
  else
    printf '%s\n' "$1" >&3
  fi
}

die_rejected() {
  emit_diag "$1"
  exit 112
}

die_unknown() {
  emit_diag "$1"
  exit 1
}

first_ob_errno() {
  # The message body may contain user values, including additional error lines.
  while IFS= read -r line; do
    case "$line" in
      "error: Error "*) tail=${line#"error: Error "} ;;
      "Error "*) tail=${line#"Error "} ;;
      "ERROR "*) tail=${line#"ERROR "} ;;
      *) continue ;;
    esac
    code=${tail%%[!0123456789]*}
    [ -n "$code" ] && [ "${#code}" -le 6 ] || continue
    case "${tail#"$code"}" in
      " ("*|":"*)
        printf '%s' "$code"
        break
        ;;
    esac
  done
}

classify_obtools_error() {
  errno=$(printf '%s\n' "$1" | first_ob_errno)

  # Only a known pre-commit rejection is safe to roll back.
  if [ -n "$errno" ]; then
    case "$errno" in
      1064|1149) reason="SQL syntax rejected" ;;
      1115) reason="unknown character set" ;;
      1193) reason="unknown system variable" ;;
      1210) reason="invalid parameter argument" ;;
      1228) reason="session-only system variable" ;;
      1229) reason="variable scope mismatch" ;;
      1230) reason="variable has no default" ;;
      1231) reason="invalid system variable value" ;;
      1232) reason="invalid system variable type" ;;
      1235) reason="unsupported parameter or value" ;;
      1238|1621) reason="read-only system variable" ;;
      1273) reason="unknown collation" ;;
      1292) reason="truncated or invalid value" ;;
      1298) reason="unknown or invalid time zone" ;;
      1525) reason="invalid value" ;;
      4147) reason="invalid or immutable parameter" ;;
      4718) reason="resource manager plan not found" ;;
      4764) reason="unknown SET option" ;;
      5023) reason="invalid parameter value type" ;;
      5099) reason="unknown parameter" ;;
      5855) reason="invalid parameter value" ;;
      1040) die_unknown "OB error 1040: too many database connections" ;;
      1045) die_unknown "OB error 1045: database authentication failed" ;;
      4012) die_unknown "OB error 4012: execution timed out, outcome unknown" ;;
      *) die_unknown "OB error ${errno}: unconfirmed or transient engine error" ;;
    esac
    die_rejected "OB error ${errno}: $reason"
  fi

  case "$1" in
    *"connection refused"*|*"no route to host"*|*"network is unreachable"*)
      die_unknown "database connection failed" ;;
    *"invalid connection"*|*"bad connection"*|*EOF*|*"broken pipe"*|*"connection reset"*)
      die_unknown "database connection lost, outcome unknown" ;;
    *timeout*|*"deadline exceeded"*)
      die_unknown "client timed out, outcome unknown" ;;
    *) die_unknown "client execution failed, outcome unknown" ;;
  esac
}

if [ "$#" -ne 1 ] && [ "$#" -ne 2 ]; then
  die_unknown "expected key [value]"
fi

if [ "${#1}" -gt 80 ]; then
  die_rejected "invalid oceanbase parameter name"
fi
case "$1" in
  ""|"_"|KB_*|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*)
    die_rejected "invalid oceanbase parameter name"
    ;;
esac

paramName="${1:?missing config}"
if [ "$#" -eq 1 ]; then
  die_rejected "parameter deletion is not supported"
fi
paramValue="${2}"

if [ -x "/kb_reload_tools/obtools" ]; then
  OB_CLI="/kb_reload_tools/obtools"
else
  OB_CLI="/kb_tools/obtools"
fi
[ -x "$OB_CLI" ] || die_unknown "obtools executable is unavailable"
case "${OB_SERVICE_PORT:-}" in
  ""|*[!0123456789]*) die_unknown "invalid or missing OB_SERVICE_PORT" ;;
esac

# obtools adds the outer quotes for observer parameters.
# Keep trailing newlines through command substitution.
escaped=$(printf '%sX' "$paramValue" | sed -e 's/\\/\\\\/g' -e "s/'/''/g") ||
  die_unknown "internal value encoding failed"

#The effective scope of the parameter modification. Valid values:
#  * MEMORY: specifies to modify only parameters in the memory, and the modification takes effect immediately. The modification becomes invalid after the server is restarted. However, no parameter supports this mode.
#  * SPFILE: specifies to modify only parameters in the configuration table. The modification takes effect after the server is restarted.
#  * BOTH: specifies to modify parameters in both the configuration table and the memory. The modification takes effect immediately and remains effective after the server is restarted.
set -- --host 127.0.0.1 -uroot -P "${OB_SERVICE_PORT}" param-update --set "${paramName}=${escaped%X}" --scope BOTH
if [ -n "${OB_ROOT_PASSWD:-}" ]; then
  set -- "$@" -p "${OB_ROOT_PASSWD}"
fi
if err=$({ "$OB_CLI" "$@" >/dev/null 3>&-; } 2>&1); then
  exit 0
fi
classify_obtools_error "$err"
