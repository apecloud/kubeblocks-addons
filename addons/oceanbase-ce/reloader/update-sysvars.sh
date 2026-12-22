#!/bin/sh
set -eu

OB_CLI="/kb_tools/obtools"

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
  printf 'Usage: %s key [value]\n' "$0" >&2
  exit 1
fi

case "$1" in
  ""|"_"|KB_*|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*)
    printf 'invalid oceanbase sysvar name: %s\n' "$1" >&2
    exit 1
    ;;
esac

paramName="${1:?missing config}"
if [ "$#" -eq 1 ]; then
  printf '%s 不支持删除\n' "$paramName" >&2
  exit 1
fi
paramValue="${2}"

if ! is_string_sysvar "$paramName" && is_bare_literal "$paramValue"; then
  literal="$paramValue"
else
  # Keep trailing newlines through command substitution.
  escaped=$(printf '%sX' "$paramValue" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")
  literal="'${escaped%X}'"
fi

set -- --host 127.0.0.1 -uroot -P "${OB_SERVICE_PORT}" var-update --set "${paramName}=${literal}"
if [ -n "${OB_ROOT_PASSWD:-}" ]; then
  set -- "$@" -p "${OB_ROOT_PASSWD}"
fi
"$OB_CLI" "$@"
