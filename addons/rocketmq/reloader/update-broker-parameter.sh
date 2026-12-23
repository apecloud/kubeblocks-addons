#!/bin/sh

is_safe_param_name() {
  case "$1" in
    ''|[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_]*) return 1 ;;
    *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*) return 1 ;;
  esac
  [ "${#1}" -le 128 ]
}

is_valid_port() {
  case "$1" in
    ''|*[!0123456789]*) return 1 ;;
  esac
  # Strip leading zeros only for the range check. mqadmin echoes the original address.
  port=${1#"${1%%[!0]*}"}
  case "$port" in
    ''|??????*) return 1 ;;
  esac
  [ "$port" -le 65535 ]
}

format_namesrv_addr() {
  rest=$1
  case "$rest" in
    ''|,*|*,|*,,*|*[[:space:]]*|*';'*) return 1 ;;
  esac
  NAMESRV_ADDR=''
  while :; do
    host=${rest%%,*}
    NAMESRV_ADDR="${NAMESRV_ADDR:+$NAMESRV_ADDR;}$host:$NAMESRV_PORT"
    case "$rest" in
      *,*) rest=${rest#*,} ;;
      *) break ;;
    esac
  done
}

resolve_mqadmin() {
  if [ -n "${ROCKETMQ_HOME:-}" ]; then
    mqadmin_bin="$ROCKETMQ_HOME/bin/mqadmin"
  elif [ -n "${ROCKETMQ_VERSION:-}" ]; then
    mqadmin_bin="/home/rocketmq/rocketmq-$ROCKETMQ_VERSION/bin/mqadmin"
  else
    fail 1 "missing RocketMQ home or version environment"
  fi
}

emit_diag() {
  printf '%.199s\n' "${safe_param:+$safe_param: }$1" >&3
  diag_sent=1
}

fail() {
  emit_diag "$2"
  exit "$1"
}

on_exit() {
  rc=$?
  # An unset variable can trigger EXIT with status zero in Bash 3.2.
  if { [ "$completed" -eq 0 ] || [ "$rc" -ne 0 ]; } && [ "$diag_sent" -eq 0 ]; then
    fail 1 "unexpected internal error during parameter update"
  fi
}

update_broker_parameter() (
  set -eu
  # Reserve the original stderr for sanitized diagnostics only.
  exec 3>&2 2>/dev/null
  safe_param=''
  completed=0
  diag_sent=0
  trap on_exit EXIT

  # Only local rejections guarantee that the broker was never contacted.
  [ -n "${1:-}" ] || fail 112 "missing parameter name"
  is_safe_param_name "$1" || fail 112 "invalid parameter name"
  safe_param=$1
  [ "$#" -ne 1 ] || fail 112 "online parameter removal is unsupported by RocketMQ"
  [ "$#" -eq 2 ] || fail 112 "expected key and value arguments"

  is_valid_port "${BROKER_PORT:-}" || fail 1 "invalid or missing BROKER_PORT"
  if ! is_valid_port "${NAMESRV_PORT:-}" || ! format_namesrv_addr "${ALL_NAMESRV_FQDN:-}"; then
    fail 1 "invalid or missing NameServer address environment"
  fi
  resolve_mqadmin
  if [ ! -f "$mqadmin_bin" ] || [ ! -x "$mqadmin_bin" ]; then
    fail 1 "mqadmin binary is not executable"
  fi

  PATH="${PATH:+$PATH:}/opt/java/openjdk/bin"
  export NAMESRV_ADDR PATH
  if ! out=$("$mqadmin_bin" updateBrokerConfig -b "127.0.0.1:$BROKER_PORT" -k "$safe_param" -v "$2" 3>&-); then
    fail 1 "mqadmin updateBrokerConfig execution failed"
  fi

  # mqadmin can print a Java exception and still exit zero.
  expected_line="update broker config success, 127.0.0.1:$BROKER_PORT"
  nl='
'
  case "${nl}${out}${nl}" in
    *"${nl}${expected_line}${nl}"*) completed=1; exit 0 ;;
    *) fail 1 "mqadmin updateBrokerConfig did not confirm success" ;;
  esac
)

if [ -z "${__SOURCED__:-}" ]; then
  update_broker_parameter "$@"
fi
