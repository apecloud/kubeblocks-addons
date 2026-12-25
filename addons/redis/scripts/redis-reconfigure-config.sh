#!/bin/sh

# Controller passes one [key, value] pair per invocation via argv.
# $1 = parameter name, $2 = parameter value.

EXIT_REJECTED=112
EXIT_UNKNOWN=1
reconfigure_err_fd=2

reconfigure_error() {
  printf '%s\n' "$1" >&"$reconfigure_err_fd"
}

format_key_label() {
  _fkl_main=${1%% *}
  _fkl_rest=${1#"$_fkl_main"}
  _fkl_rest=${_fkl_rest# }
  case "$_fkl_main" in
    ''|*[!A-Za-z0-9_.-]*) printf '%s\n' '<invalid-key>'; return ;;
  esac
  if [ "${#_fkl_main}" -gt 64 ]; then
    printf '%s\n' '<invalid-key>'
    return
  fi

  case "$_fkl_main" in
    client-output-buffer-limit)
      case "$_fkl_rest" in
        normal|replica|slave|pubsub) printf '%s %s\n' "$_fkl_main" "$_fkl_rest"; return ;;
      esac ;;
    save)
      case "$_fkl_rest" in
        ''|*[!0-9]*) ;;
        *) if [ "${#_fkl_rest}" -le 10 ]; then
             printf '%s %s\n' "$_fkl_main" "$_fkl_rest"
             return
           fi ;;
      esac ;;
  esac
  printf '%s\n' "$_fkl_main"
}

init_reconfigure_env() {
  unset REDISCLI_AUTH
  [ -z "${REDIS_DEFAULT_PASSWORD:-}" ] || export REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
  service_port=${SERVICE_PORT:-6379}
}

redis_config() {
  # Distinguish RESP errors and quoted bulk strings from a status reply.
  _rc_mode=""
  [ "$1" != SET ] || _rc_mode=--no-raw
  # TLS options intentionally expand into separate arguments.
  # shellcheck disable=SC2086
  redis-cli ${_rc_mode:+"$_rc_mode"} ${REDIS_CLI_TLS_CMD:-} -p "$service_port" CONFIG "$@"
}

to_bytes() {
  case "$1" in
    *[kK][bB]) _tb_num=${1%??} _tb_unit=1024 ;;
    *[mM][bB]) _tb_num=${1%??} _tb_unit=1048576 ;;
    *[gG][bB]) _tb_num=${1%??} _tb_unit=1073741824 ;;
    *[kK]) _tb_num=${1%?} _tb_unit=1000 ;;
    *[mM]) _tb_num=${1%?} _tb_unit=1000000 ;;
    *[gG]) _tb_num=${1%?} _tb_unit=1000000000 ;;
    *[bB]) _tb_num=${1%?} _tb_unit=1 ;;
    *) _tb_num="" ;;
  esac
  case "$_tb_num" in
    ''|*[!0-9]*|0?*) printf '%s\n' "$1" ;;
    *) echo $((_tb_num * _tb_unit)) ;;
  esac
}

normalize_tokens() {
  set -- $1
  _nt_out=""
  for _nt_tok; do
    _nt_out="${_nt_out:+$_nt_out }$(to_bytes "$_nt_tok")"
  done
  echo "$_nt_out"
}

values_match() {
  [ "$1" = "$2" ] && return 0
  [ "$(to_bytes "$1")" = "$(to_bytes "$2")" ] && return 0
  return 1
}

# Return a safe rejection code only when the server outcome is known.
set_rejection_code() {
  case "$1" in
    "(error) "*)
      _src_code=$(printf '%s\n' "$1" | awk 'NR==1 {print $2}')
      _src_fallback="server error" ;;
    "")
      [ "$2" -ne 0 ] || return 1
      case "$3" in
        *'
'*) return 1 ;;
        "AUTH failed: "*) ;;
        *) return 1 ;;
      esac
      # Later clients may send SET even after AUTH failed.
      case "$(redis-cli --version 2>/dev/null)" in
        "redis-cli 6.2"|"redis-cli 6.2."*) ;;
        *) return 1 ;;
      esac
      _src_code=$(printf '%s\n' "$3" | awk '{print $3}')
      _src_fallback=AUTH ;;
    *)
      _src_code=$(printf '%s\n' "$1" | awk 'NR==1 {print $1}')
      case "$_src_code" in
        ERR|NOAUTH|WRONGPASS|NOPERM|READONLY|BUSY|LOADING|MISCONF|OOM|MASTERDOWN|EXECABORT|CLUSTERDOWN|TRYAGAIN|NOPROTO|DENIED)
          printf '%s\n' "$_src_code"; return ;;
        *) return 1 ;;
      esac ;;
  esac
  case "$_src_code" in
    ''|*[!A-Z]*) _src_code=$_src_fallback ;;
  esac
  [ "${#_src_code}" -le 24 ] || _src_code=$_src_fallback
  printf '%s\n' "$_src_code"
}

apply_parameter() {
  _ap_label=$(format_key_label "$1")
  _ap_key="$1"
  _ap_value="$2"
  _ap_subkey=""
  [ "$_ap_value" = '""' ] && _ap_value=""

  # Handle subkey parameters: "client-output-buffer-limit normal" -> key + subkey
  case "$_ap_key" in
    *" "*)
      _ap_subkey="${_ap_key#* }"
      _ap_key="${_ap_key%% *}"
      _ap_value="${_ap_subkey} ${_ap_value}"
      ;;
  esac

  _ap_set_rc=0
  _ap_err=""
  if _ap_err_file=$(mktemp "${TMPDIR:-/tmp}/redis-reconf.XXXXXX" 2>/dev/null); then
    _ap_reply=$(redis_config SET "$_ap_key" "$_ap_value" 2>"$_ap_err_file") || _ap_set_rc=$?
    _ap_err=$(cat "$_ap_err_file" 2>/dev/null) || _ap_err=""
    rm -f "$_ap_err_file" 2>/dev/null
  else
    _ap_reply=$(redis_config SET "$_ap_key" "$_ap_value" 2>/dev/null) || _ap_set_rc=$?
  fi

  if [ "$_ap_set_rc" -ne 0 ] || [ "$_ap_reply" != OK ]; then
    if _ap_code=$(set_rejection_code "$_ap_reply" "$_ap_set_rc" "$_ap_err"); then
      reconfigure_error "ERROR: CONFIG SET $_ap_label rejected ($_ap_code)"
      return "$EXIT_REJECTED"
    fi
    if [ "$_ap_set_rc" -ne 0 ]; then
      reconfigure_error "ERROR: CONFIG SET $_ap_label outcome unknown (client exit $_ap_set_rc)"
    else
      reconfigure_error "ERROR: CONFIG SET $_ap_label outcome unknown (unexpected reply)"
    fi
    return "$EXIT_UNKNOWN"
  fi
  echo OK

  _ap_get_output=$(redis_config GET "$_ap_key" 2>/dev/null) || {
    _ap_get_rc=$?
    reconfigure_error "ERROR: CONFIG GET $_ap_label failed after SET (client exit $_ap_get_rc)"
    return "$EXIT_UNKNOWN"
  }
  _ap_key_lower=$(printf '%s\n' "$_ap_key" | tr 'A-Z' 'a-z')
  _ap_get_key=$(printf '%s\n' "$_ap_get_output" | awk 'NR==1 {print}' | tr 'A-Z' 'a-z')
  _ap_actual=$(printf '%s\n' "$_ap_get_output" | awk 'NR==2 {print}')
  if [ "$_ap_get_key" != "$_ap_key_lower" ] ||
     { [ -z "$_ap_subkey" ] && [ -n "$_ap_value" ] && [ -z "$_ap_actual" ]; }; then
    reconfigure_error "ERROR: CONFIG GET $_ap_label returned empty or unexpected key after SET"
    return "$EXIT_UNKNOWN"
  fi
  if [ -n "$_ap_subkey" ]; then
    _ap_norm_expected="$(normalize_tokens "$_ap_value")"
    _ap_norm_actual="$(normalize_tokens "$_ap_actual")"
    _ap_readback_ok=0
    case " $_ap_norm_actual " in
      *" $_ap_norm_expected "*) _ap_readback_ok=1 ;;
    esac
    if [ "$_ap_readback_ok" = 0 ]; then
      case "$_ap_subkey" in
        replica) _ap_alias_expected="slave ${_ap_norm_expected#replica }" ;;
        slave)   _ap_alias_expected="replica ${_ap_norm_expected#slave }" ;;
        *)       _ap_alias_expected="" ;;
      esac
      [ -n "$_ap_alias_expected" ] && case " $_ap_norm_actual " in
        *" $_ap_alias_expected "*) _ap_readback_ok=1 ;;
      esac
    fi
    [ "$_ap_readback_ok" = 1 ]
  else
    if [ "$_ap_key_lower" = "notify-keyspace-events" ]; then
      # Redis may reorder event flags. Only compare empty vs non-empty.
      [ -z "$_ap_actual" ] || [ -n "$_ap_value" ]
    else
      values_match "$_ap_actual" "$_ap_value"
    fi
  fi || {
    reconfigure_error "ERROR: CONFIG SET $_ap_label readback mismatch"
    return "$EXIT_UNKNOWN"
  }
  return 0
}

${__SOURCED__:+false} : || return 0
exec 3>&2 2>/dev/null
reconfigure_err_fd=3

if [ "$#" -eq 1 ] && [ -n "$1" ]; then
  reconfigure_error "ERROR: online removal of $(format_key_label "$1") is not supported"
  exit "$EXIT_REJECTED"
fi
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  if [ "$#" -ge 3 ] && [ -n "$1" ]; then
    reconfigure_error "ERROR: reconfigure for $(format_key_label "$1") requires 2 args (got $#)"
  else
    reconfigure_error "ERROR: reconfigure requires a non-empty key and one value (got $# args)"
  fi
  exit "$EXIT_REJECTED"
fi

if [ ! -r /scripts/redis-cli-tls.sh ] || ! . /scripts/redis-cli-tls.sh >/dev/null; then
  reconfigure_error "ERROR: failed to load TLS configuration for $(format_key_label "$1")"
  exit "$EXIT_UNKNOWN"
fi
init_reconfigure_env
apply_parameter "$1" "$2"
exit $?
