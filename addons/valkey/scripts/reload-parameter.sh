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
  # Removal: restore the value an unconfigured server starts with, which is
  # the config/valkey-config.tpl value or else the engine default.
  # Keep this list in sync with dynamicParameters in paramsdef.yaml.
  case "${valkey_param}" in
    activedefrag|rdb-del-sync-files|repl-disable-tcp-nodelay) param_value="no" ;;
    lazyfree-lazy-eviction|lazyfree-lazy-expire|lazyfree-lazy-server-del|lazyfree-lazy-user-del|\
    replica-lazy-flush|appendonly|rdbchecksum|rdbcompression|replica-read-only|replica-serve-stale-data|\
    repl-diskless-sync|stop-writes-on-bgsave-error)
      param_value="yes" ;;
    acllog-max-len|hash-max-listpack-entries|set-max-listpack-entries|slowlog-max-len|\
    zset-max-listpack-entries)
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
    list-compress-depth|min-replicas-to-write|timeout) param_value="0" ;;
    list-max-listpack-size) param_value="-2" ;;
    loglevel) param_value="notice" ;;
    maxmemory)
      # The template sets 80% of the memory limit when one is known.
      if [[ "${PHY_MEMORY:-0}" =~ ^[1-9][0-9]{0,17}$ ]]; then
        param_value=$((PHY_MEMORY * 8 / 10))
      else
        param_value="0"
      fi ;;
    maxmemory-policy) param_value="noeviction" ;;
    maxmemory-samples|repl-diskless-sync-delay) param_value="5" ;;
    notify-keyspace-events) param_value="" ;;
    proto-max-bulk-len) param_value="536870912" ;;
    repl-backlog-size) param_value="10485760" ;;
    repl-backlog-ttl) param_value="3600" ;;
    repl-diskless-load) param_value="disabled" ;;
    repl-timeout) param_value="60" ;;
    save) param_value="3600 1 300 100 60 10000" ;;
    set-max-intset-entries) param_value="512" ;;
    slowlog-log-slower-than) param_value="10000" ;;
    tcp-keepalive) param_value="300" ;;
    maxclients)
      # Startup lowers maxclients to fit the open file limit.
      emit_key_err "online removal unsupported: startup value is not known"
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
  "OK") ;;
  "NOAUTH"*|"WRONGPASS"*|"NOPERM"*)
    emit_key_err "valkey authentication or permission check failed"
    exit 1 ;;
  "LOADING"*|"BUSY"*|"MASTERDOWN"*)
    emit_key_err "valkey engine temporarily busy or loading"
    exit 1 ;;
  *"ERR Unknown option"*|*"can't set"*|*"not allowed"*)
    emit_key_err "CONFIG SET rejected: unknown or immutable parameter"
    exit 112 ;;
  "ERR "*out\ of\ range*|"ERR "*integer*|"ERR "*memory*)
    emit_key_err "CONFIG SET rejected: value out of range or bad format"
    exit 112 ;;
  "ERR "*[Ii]nvalid\ argument*|"ERR "*[Ii]nvalid\ save*|"ERR "*invalid*)
    emit_key_err "CONFIG SET rejected: invalid argument"
    exit 112 ;;
  "ERR "*)
    emit_key_err "CONFIG SET rejected by engine"
    exit 112 ;;
  *)
    emit_key_err "CONFIG SET returned unexpected response"
    exit 1 ;;
esac

has_p=0
if [ "${valkey_param}" = "notify-keyspace-events" ]; then
  _ver="${VALKEY_SERVER_VERSION:-$(valkey-server --version 2>/dev/null || true)}"
  if [[ "$_ver" =~ v=([0-9]+)\.([0-9]+) ]]; then
    major=${BASH_REMATCH[1]}
    minor=${BASH_REMATCH[2]}
    if (( major > 9 || (major == 9 && minor >= 2) )); then
      has_p=1
    fi
  fi
fi

# Stream the raw reply to preserve an empty second line. ENVIRON keeps
# backslashes literal, and concatenating "" forces exact string comparisons.
timeout 10 "${cli_base[@]}" --raw CONFIG GET "${valkey_param}" |
  KEY="$valkey_param" EXPECTED="$param_value" HAS_P="$has_p" awk '
  function bytes(value,    num, unit, base, power) {
    if (value !~ /^[0-9]+([bB]|[kKmMgGtT][bB]?)$/) return value
    num = value
    sub(/[a-zA-Z]+$/, "", num)
    if (length(num) > 12) return value
    unit = tolower(substr(value, length(num) + 1))
    base = length(unit) == 2 ? 1024 : 1000
    power = index("kmgt", substr(unit, 1, 1))
    return sprintf("%.0f", num * (base ^ power))
  }
  function events(value,    order, result, i, bit) {
    order = "g$lshzxetdpnKEm"
    gsub(/A/, all_events, value)
    for (i = 1; i <= length(order); i++) {
      bit = substr(order, i, 1)
      if (index(value, bit)) result = result bit
    }
    return result
  }
  function digits(value) {
    if (value !~ /^[0-9]+$/) return value
    sub(/^0+/, "", value)
    return value == "" ? "0" : value
  }
  function schedule(value,    field, n, i, result) {
    n = split(value, field, /[[:space:]]+/)
    for (i = 1; i <= n; i++) {
      if (field[i] != "") result = result (result == "" ? "" : " ") digits(field[i])
    }
    return result
  }
  function matches(actual, expected) {
    if ("" actual == "" expected) return 1
    if (actual == "" || expected == "") return 0
    if ("" bytes(actual) == "" bytes(expected)) return 1
    if (key == "notify-keyspace-events") {
      all_events = "g$lshzxetd"
      if (ENVIRON["HAS_P"] == 1) all_events = all_events "p"
      allowed = "^[A" all_events "nKEm]*$"
      return actual ~ allowed && expected ~ allowed && events(actual) == events(expected)
    }
    if (key == "save") return "" schedule(actual) == "" schedule(expected)
    return 0
  }
  NR == 1 { name = $0 }
  NR == 2 { actual = $0 }
  END {
    key = ENVIRON["KEY"]
    if (NR != 2 || "" name != "" key) exit 1
    if (!matches(actual, ENVIRON["EXPECTED"])) exit 3
  }'
case "${PIPESTATUS[0]}:${PIPESTATUS[1]}" in
  0:0) exit 0 ;;
  0:3) emit_key_err "CONFIG GET readback value mismatch" ;;
  *)   emit_key_err "CONFIG GET verification failed" ;;
esac
exit 1
