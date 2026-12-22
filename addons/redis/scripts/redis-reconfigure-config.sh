#!/bin/sh

# Controller passes one [key, value] pair per invocation via argv.
# $1 = parameter name, $2 = parameter value.

init_reconfigure_env() {
  unset REDISCLI_AUTH
  [ -z "${REDIS_DEFAULT_PASSWORD:-}" ] || export REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
  service_port=${SERVICE_PORT:-6379}
}

redis_config() {
  # TLS options intentionally expand into separate arguments.
  # shellcheck disable=SC2086
  redis-cli ${REDIS_CLI_TLS_CMD:-} -p "$service_port" CONFIG "$@"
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

apply_parameter() {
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

  # Older redis-cli versions also exit zero for server errors.
  if ! _ap_reply=$(redis_config SET "$_ap_key" "$_ap_value") || [ "$_ap_reply" != OK ]; then
    _ap_code=$(printf '%s\n' "$_ap_reply" | awk 'NR==1 {print $1}')
    case "$_ap_code" in
      ''|*[!A-Z]*) _ap_code="unexpected reply" ;;
    esac
    echo "ERROR: CONFIG SET $_ap_key failed ($_ap_code)" >&2
    return 1
  fi
  echo OK

  _ap_get_output=$(redis_config GET "$_ap_key") || {
    echo "ERROR: CONFIG GET $_ap_key failed (redis-cli exit $?)" >&2
    return 1
  }
  _ap_key_lower=$(printf '%s\n' "$_ap_key" | tr 'A-Z' 'a-z')
  _ap_get_key=$(printf '%s\n' "$_ap_get_output" | awk 'NR==1 {print}' | tr 'A-Z' 'a-z')
  if [ "$_ap_get_key" != "$_ap_key_lower" ]; then
    echo "ERROR: CONFIG GET $_ap_key returned nothing after SET" >&2
    return 1
  fi
  _ap_actual=$(printf '%s\n' "$_ap_get_output" | awk 'NR==2 {print}')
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
    [ "$_ap_readback_ok" = 1 ] || {
      echo "ERROR: CONFIG SET $_ap_key readback does not contain requested subparameter" >&2
      return 1
    }
  else
    if [ -z "$_ap_actual" ] && [ -n "$_ap_value" ]; then
      echo "ERROR: CONFIG GET $_ap_key returned nothing after SET" >&2
      return 1
    fi
    if [ "$_ap_key_lower" = "notify-keyspace-events" ]; then
      # Redis may reorder event flags. Only compare empty vs non-empty.
      [ -z "$_ap_actual" ] || [ -n "$_ap_value" ]
    else
      values_match "$_ap_actual" "$_ap_value"
    fi || {
      echo "ERROR: CONFIG SET $_ap_key readback mismatch" >&2
      return 1
    }
  fi

  echo "INFO: CONFIG SET $_ap_key applied and verified" >&2
  return 0
}

${__SOURCED__:+false} : || return 0

if [ $# -ne 2 ] || [ -z "$1" ]; then
  echo "ERROR: reconfigure requires a non-empty key and exactly one value (received $# args)" >&2
  exit 1
fi

. /scripts/redis-cli-tls.sh
init_reconfigure_env
apply_parameter "$1" "$2"
exit $?
