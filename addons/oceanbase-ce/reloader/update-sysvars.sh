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

is_string_sysvar() {
  case "$1" in
    _clear_last_archive_timestamp|_create_audit_purge_job|_drop_audit_purge_job|\
    _set_last_archive_timestamp|_set_purge_job_interval|_set_purge_job_status|\
    concurrent_insert|default_authentication_plugin|default_storage_engine|\
    disabled_storage_engines|have_openssl|have_profiling|have_ssl|hostname|\
    init_connect|lc_messages|ob_log_level|ob_tcp_invited_nodes|\
    optimizer_features_enable|resource_manager_plan|runtime_filter_type|\
    secure_file_priv|session_track_system_variables|ssl_ca|ssl_capath|ssl_cert|\
    ssl_cipher|ssl_crl|ssl_crlpath|ssl_key|time_format|time_zone|tls_version|\
    tmpdir|transaction_isolation|tx_isolation|version|version_compile_machine|\
    version_compile_os) return 0 ;;
    *) return 1 ;;
  esac
}

is_bare_literal() {
  case "$1" in
    [Tt][Rr][Uu][Ee]|[Ff][Aa][Ll][Ss][Ee]) return 0 ;;
  esac
  # Check the whole value, including any embedded newlines.
  case "${1#-}" in
    ""|*[!0123456789.]*|.*|*.|*.*.*) return 1 ;;
    *) return 0 ;;
  esac
}

if [ "$#" -ne 1 ] && [ "$#" -ne 2 ]; then
  die_unknown "expected key [value]"
fi

if [ "${#1}" -gt 80 ]; then
  die_rejected "invalid oceanbase sysvar name"
fi
case "$1" in
  ""|"_"|KB_*|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*)
    die_rejected "invalid oceanbase sysvar name"
    ;;
esac

paramName="${1:?missing config}"
if [ "$#" -eq 1 ]; then
  die_rejected "system variable deletion is not supported"
fi
paramValue="${2}"

OB_CLI="/kb_tools/obtools"
[ -x "$OB_CLI" ] || die_unknown "obtools executable is unavailable"
case "${OB_SERVICE_PORT:-}" in
  ""|*[!0123456789]*) die_unknown "invalid or missing OB_SERVICE_PORT" ;;
esac

if ! is_string_sysvar "$paramName" && is_bare_literal "$paramValue"; then
  literal="$paramValue"
else
  # Keep trailing newlines through command substitution.
  escaped=$(printf '%sX' "$paramValue" | sed -e 's/\\/\\\\/g' -e "s/'/''/g") ||
    die_unknown "internal value encoding failed"
  literal="'${escaped%X}'"
fi

set -- --host 127.0.0.1 -uroot -P "${OB_SERVICE_PORT}" var-update --set "${paramName}=${literal}"
if [ -n "${OB_ROOT_PASSWD:-}" ]; then
  set -- "$@" -p "${OB_ROOT_PASSWD}"
fi
if err=$({ "$OB_CLI" "$@" >/dev/null 3>&-; } 2>&1); then
  exit 0
fi
classify_obtools_error "$err"
