#!/bin/bash
# KubeBlocks invokes this action once per key. Only a definite rejection
# (112) triggers rollback. Report uncertain outcomes as 1.
set -u
exec 3>&2 2>/dev/null
_err_emitted=0

# Only static diagnostics and validated parameter names may reach the agent.
emit_err() {
  _err_emitted=1
  printf '%s\n' "$1" >&3
}

emit_key_err() {
  _err_emitted=1
  printf '%s: %s\n' "${valkey_param}" "$1" >&3
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
_on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "${_err_emitted}" -eq 0 ]; then
    printf '%s\n' "reconfigure action terminated unexpectedly" >&3
  fi
}
trap '_on_exit' EXIT
trap 'exit 1' HUP INT TERM

export LC_ALL=C
if [ "$#" -eq 0 ] || [ "$#" -gt 2 ] || [ -z "${1:-}" ]; then
  emit_err "invalid reconfigure argument count"
  exit 1
fi
if [[ "$1" == *$'\n'* || "$1" == *$'\r'* ]]; then
  emit_err "invalid parameter name format"
  exit 112
fi
valkey_param=$(printf '%s' "$1" | tr '[:upper:]_' '[:lower:]-')
if ! [[ "${valkey_param}" =~ ^[a-z0-9-]+$ ]] || [ "${#valkey_param}" -gt 64 ]; then
  emit_err "invalid parameter name format"
  exit 112
fi

if [ "$#" -eq 1 ]; then
  # Removal: restore the engine default when this key is absent from valkey.conf.
  # Keep this list in sync with dynamicParameters in paramsdef.yaml.
  case "${valkey_param}" in
    activedefrag|appendonly|rdb-del-sync-files|repl-disable-tcp-nodelay) param_value="no" ;;
    lazyfree-lazy-eviction|lazyfree-lazy-expire|lazyfree-lazy-server-del|lazyfree-lazy-user-del|\
    replica-lazy-flush|rdbcompression|replica-read-only|replica-serve-stale-data|\
    repl-diskless-sync|stop-writes-on-bgsave-error)
      param_value="yes" ;;
    acllog-max-len|set-max-listpack-entries|slowlog-max-len|zset-max-listpack-entries)
      param_value="128" ;;
    hash-max-listpack-value|set-max-listpack-value|zset-max-listpack-value) param_value="64" ;;
    active-defrag-cycle-max) param_value="25" ;;
    active-defrag-cycle-min|active-expire-effort|lfu-decay-time) param_value="1" ;;
    active-defrag-ignore-bytes) param_value="104857600" ;;
    appendfsync) param_value="everysec" ;;
    auto-aof-rewrite-min-size) param_value="67108864" ;;
    auto-aof-rewrite-percentage|replica-priority) param_value="100" ;;
    hll-sparse-max-bytes) param_value="3000" ;;
    lfu-log-factor|min-replicas-max-lag) param_value="10" ;;
    list-compress-depth|maxmemory|min-replicas-to-write|timeout) param_value="0" ;;
    list-max-listpack-size) param_value="-2" ;;
    loglevel) param_value="notice" ;;
    maxmemory-policy) param_value="noeviction" ;;
    maxmemory-samples|repl-diskless-sync-delay) param_value="5" ;;
    notify-keyspace-events) param_value="" ;;
    proto-max-bulk-len) param_value="536870912" ;;
    repl-backlog-size) param_value="10485760" ;;
    repl-backlog-ttl) param_value="3600" ;;
    repl-diskless-load) param_value="disabled" ;;
    repl-timeout) param_value="60" ;;
    save) param_value="3600 1 300 100 60 10000" ;;
    hash-max-listpack-entries|set-max-intset-entries) param_value="512" ;;
    slowlog-log-slower-than) param_value="10000" ;;
    tcp-keepalive) param_value="300" ;;
    maxclients)
      # Startup lowers maxclients to fit the open file limit.
      emit_key_err "online removal unsupported: startup value varies"
      exit 112 ;;
    *)
      emit_key_err "online removal unsupported for non-dynamic parameter"
      exit 112 ;;
  esac
else
  param_value="$2"
  if [ "${#param_value}" -ge 2 ] && [[ "${param_value}" == '"'*'"' ]]; then
    param_value="${param_value:1:${#param_value}-2}"
  fi
fi

cli_base=(valkey-cli --no-auth-warning -h 127.0.0.1 -p "${SERVICE_PORT:-6379}")
if [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ]; then
  cli_base+=(-a "${VALKEY_DEFAULT_PASSWORD}")
fi
if [ -n "${VALKEY_CLI_TLS_ARGS:-}" ]; then
  read -r -a tls_args <<< "${VALKEY_CLI_TLS_ARGS}"
  cli_base+=("${tls_args[@]}")
fi

if ! output=$(timeout 15 "${cli_base[@]}" CONFIG SET "${valkey_param}" "${param_value}" 2>&1); then
  emit_key_err "CONFIG SET timed out or client connection failed"
  exit 1
fi
# valkey-cli can exit successfully for protocol errors.
case "${output}" in
  "OK") exit 0 ;;
  "NOAUTH"*|"WRONGPASS"*|"NOPERM"*)
    emit_key_err "valkey authentication or permission check failed"
    exit 1 ;;
  "LOADING"*|"BUSY"*|"MASTERDOWN"*)
    emit_key_err "valkey engine temporarily busy or loading"
    exit 1 ;;
  *"ERR Unknown option"*|*"can't set"*|*"not allowed"*)
    emit_key_err "CONFIG SET rejected: unknown or immutable parameter"
    exit 112 ;;
  # Value validation messages from src/config.c.
  "ERR "*"must be "*|"ERR "*"couldn't be parsed"*|"ERR "*[Ii]nvalid*|"ERR "*"less or equal"*|"ERR "*"not able to handle the specified number of clients"*)
    emit_key_err "CONFIG SET rejected: invalid value"
    exit 112 ;;
  "ERR "*)
    # Apply failures such as a failed fork can succeed on retry.
    emit_key_err "CONFIG SET failed in engine"
    exit 1 ;;
  *)
    emit_key_err "CONFIG SET returned unexpected response"
    exit 1 ;;
esac
