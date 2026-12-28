#!/bin/bash
# One best-effort pass per data pod start (VALK-23). RESET only Sentinels
# with confirmed aliases. Stale down replicas alone never trigger cleanup.
# Never run this from memberLeave or a probe.

# shellcheck disable=SC2034
ut_mode="false"

log_prune() {
  printf 'valkey-sentinel-prune: %s\n' "$1"
}

read_uptime() {
  read -r uptime _ < /proc/uptime
}

# All monotonic timestamps and deadlines use /proc/uptime's centiseconds.
now() {
  local uptime
  read_uptime || return 1
  [[ $uptime =~ ^([0-9]+)\.([0-9]{2})$ ]] || return 1
  clock=$((10#${BASH_REMATCH[1]} * 100 + 10#${BASH_REMATCH[2]}))
}

pause_for() {
  local seconds=$1
  now && (( clock + seconds * 100 <= deadline )) || return 1
  sleep_when_ut_mode_false "$seconds"
  now && (( clock < deadline ))
}

# The lease reader is the only long-lived connection. Its stdin stays open
# until the task exits, bounded by the entrypoint's timeout 300.
prune_cli() {
  local mode=$1 host=$2 port=$3 password=${VALKEY_DEFAULT_PASSWORD:-} limit=300 duration
  shift 3
  local -a cmd=(valkey-cli --no-auth-warning --raw -h "$host" -p "$port") tls=()
  if [[ $mode == sentinel ]]; then password=${SENTINEL_PASSWORD:-}; fi
  if [[ -n $password ]]; then cmd+=(-a "$password"); fi
  read -ra tls <<< "${VALKEY_CLI_TLS_ARGS:-}"
  cmd+=("${tls[@]}")
  if [[ $mode == lease ]]; then
    exec "${cmd[@]}"
  fi
  if [[ -n ${deadline:-} ]] && (( deadline - clock < limit )); then
    limit=$((deadline - clock))
  fi
  (( limit > 0 )) || return 1
  if (( limit % 100 == 0 )); then
    duration=$((limit / 100))
  else
    printf -v duration '%d.%02d' "$((limit / 100))" "$((limit % 100))"
  fi
  timeout "$duration" "${cmd[@]}" "$@"
}

query() {
  now && (( clock < deadline )) || return 1
  send_query "$@"
}

# Stamp the return before parsing. Never log CLI output (including errors).
send_query() {
  reply=$(prune_cli "$@" 2>/dev/null) || return 1
  now && (( clock <= deadline )) || return 1
  reply=${reply//$'\r'/}
}

sentinel() {
  local host=$1
  shift
  query sentinel "$host" "${SENTINEL_SERVICE_PORT:-26379}" SENTINEL "$@"
}

wait_local_ready() {
  deadline=$((started + 6000))
  while :; do
    if query data 127.0.0.1 "${SERVICE_PORT:-6379}" INFO replication; then
      if [[ $reply =~ (^|$'\n')role:master($|$'\n') ]] ||
         [[ $reply =~ (^|$'\n')role:slave($|$'\n') && $reply =~ (^|$'\n')master_link_status:up($|$'\n') ]]; then
        return 0
      fi
    fi
    pause_for 1 || return 1
  done
}

# --raw flattens records into alternating lines. Keep empty values in
# place, and recognize "name" only at a key boundary.
records() {
  local host=$1 command=$2
  sentinel "$host" "$command" "$master_name" || return 1
  rows=()
  cursor=0
  if [[ -n $reply ]]; then mapfile -t rows <<< "$reply"; fi
  (( ${#rows[@]} % 2 == 0 ))
}

next_record() {
  local key
  fields=()
  [[ ${rows[cursor]} == name ]] || return 1
  while (( cursor < ${#rows[@]} )); do
    key=${rows[cursor]}
    [[ $key =~ ^[a-zA-Z0-9_-]+$ && ! ${fields[$key]+set} ]] || return 1
    fields[$key]=${rows[cursor+1]}
    cursor=$((cursor + 2))
    [[ ${rows[cursor]} == name ]] && break
  done
  [[ -n ${fields[name]} ]]
}

# Anchor the primary once. All later samples, including convergence polls,
# must refer to the same address, process and config epoch.
read_master() {
  local s=$1
  records "$s" MASTER && next_record && (( cursor == ${#rows[@]} )) || return 1
  [[ ${fields[name]} == "$master_name" && ${fields[flags]} == master &&
     ${fields[role-reported]} == master && -n ${fields[ip]} &&
     ${fields[port]} =~ ^[1-9][0-9]*$ && ${fields[config-epoch]} =~ ^[0-9]+$ &&
     ${fields[runid]} =~ ^[[:xdigit:]]+$ && ${fields[num-slaves]} =~ ^[0-9]+$ ]] || return 1
  if [[ -z $primary_host ]]; then
    primary_host=${fields[ip]}
    primary_port=${fields[port]}
    primary_id=${fields[runid]}
    epoch=${fields[config-epoch]}
  fi
  replica_count[$s]=${fields[num-slaves]}
  [[ ${fields[ip]} == "$primary_host" && ${fields[port]} == "$primary_port" &&
     ${fields[runid]} == "$primary_id" && ${fields[config-epoch]} == "$epoch" ]]
}

verify_master() {
  local s
  for s in "${sentinels[@]}"; do read_master "$s" || return 1; done
  query data "$primary_host" "$primary_port" INFO server replication || return 1
  [[ $reply =~ (^|$'\n')role:master($|$'\n') &&
     $reply =~ (^|$'\n')run_id:([[:xdigit:]]+)($|$'\n') && ${BASH_REMATCH[2]} == "$primary_id" ]]
}

release_lease() {
  if [[ -n $lease_pid ]]; then
    exec {lease_fd}>&-
    kill "$lease_pid" 2>/dev/null || true
    wait "$lease_pid" 2>/dev/null || true
  fi
}

verify_lease() {
  local line name id own minimum matches=0
  query data "$primary_host" "$primary_port" CLIENT LIST TYPE normal || return 1
  while IFS= read -r line; do
    [[ $line =~ (^|[[:space:]])name=(valkey-sentinel-prune-[^[:space:]]*) ]] || continue
    name=${BASH_REMATCH[2]}
    [[ $line =~ ^id=([0-9]+)[[:space:]] ]] || return 1
    id=${BASH_REMATCH[1]}
    if [[ -z $minimum ]] || (( id < minimum )); then minimum=$id; fi
    if [[ $name == "$lease_name" ]]; then
      own=$id
      matches=$((matches + 1))
    fi
  done <<< "$reply"
  (( matches == 1 )) && [[ $own == "$minimum" && $own == "${lease_id:-$own}" ]] || return 1
  kill -0 "$lease_pid" 2>/dev/null || return 1
  lease_id=$own
}

acquire_lease() {
  # Holding the write FD open avoids an orphaned sleep process. The reader
  # execs valkey-cli so the EXIT trap can also terminate a stalled connect.
  exec {lease_fd}> >(prune_cli lease "$primary_host" "$primary_port" >/dev/null 2>&1) || return 1
  lease_pid=$!
  printf 'CLIENT SETNAME %s\n' "$lease_name" >&"$lease_fd" || return 1
  pause_for 2 || return 1
  until verify_lease; do
    pause_for 10 || return 1
  done
  log_prune "lease: acquired id=$lease_id"
}

# L is the primary's online membership, keyed by advertised address. Query
# each actual endpoint, including its announced port, for its process ID.
read_live_replicas() {
  local line ip port address id connected
  live=()
  live_ids=()
  while IFS= read -r line; do
    case "$line" in
      connected_slaves:*) connected=${line#*:} ;;
      slave[0-9]*:*)
        [[ $line =~ ^slave[0-9]+:ip=([^,]+),port=([1-9][0-9]*),state=online(,|$) ]] || return 1
        ip=${BASH_REMATCH[1]}
        port=${BASH_REMATCH[2]}
        address="$ip:$port"
        if [[ $ip == *:* ]]; then address="[$ip]:$port"; fi
        query data "$ip" "$port" INFO server || return 1
        [[ $reply =~ (^|$'\n')run_id:([[:xdigit:]]+)($|$'\n') ]] || return 1
        id=${BASH_REMATCH[2]}
        [[ $id != "$primary_id" && -z ${live_ids[$id]} && -z ${live[$address]} ]] || return 1
        live[$address]=$id
        live_ids[$id]=1 ;;
    esac
  done <<< "$reply"
  [[ $connected == "${#live[@]}" ]]
}

# Peers advertise their persistent Sentinel MYID, not INFO server's run_id.
read_sentinel_ids() {
  local s
  owners=()
  for s in "${sentinels[@]}"; do
    sentinel "$s" MYID && [[ $reply =~ ^[[:xdigit:]]+$ && -z ${owners[$reply]} ]] || return 1
    owners[$reply]=$s
  done
}

check_peers() {
  local s=$1 id
  local -A seen=()
  records "$s" SENTINELS || return 1
  while (( cursor < ${#rows[@]} )); do
    next_record || return 1
    id=${fields[runid]}
    [[ -n $id && -n ${owners[$id]} && ${owners[$id]} != "$s" && -z ${seen[$id]} &&
       -n ${fields[flags]} && ! ,${fields[flags]}, =~ ,(s_down|disconnected), ]] || return 1
    seen[$id]=1
  done
  (( ${#seen[@]} == ${#sentinels[@]} - 1 ))
}

# RESET forgets every entry. Count non-live replicas down for at least 10s
# separately from aliases and require them to disappear after RESET.
read_replicas() {
  local s=$1 name id flags key
  local -A seen=()
  records "$s" REPLICAS || return 1
  while (( cursor < ${#rows[@]} )); do
    next_record || return 1
    name=${fields[name]}
    flags=${fields[flags]}
    id=${fields[runid]}
    [[ -z ${seen[$name]} && -n $flags ]] || return 1
    seen[$name]=1
    [[ ,$flags, =~ ,(reconf_[^,]*|promoted), ]] && return 1
    if [[ ,$flags, =~ ,(s_down|disconnected), ]]; then
      if [[ -z ${live[$name]} && ,$flags, == *,slave,* && ,$flags, == *,s_down,* &&
            $flags =~ ^(slave|s_down|disconnected)(,(slave|s_down|disconnected))*$ &&
            ${fields[role-reported]} == slave &&
            ( -z $id || ( $id =~ ^[[:xdigit:]]+$ && $id != "$primary_id" ) ) &&
            ${fields[s-down-time]} =~ ^[0-9]+$ ]] &&
         (( 10#${fields[s-down-time]} >= 10000 )); then
        stale_down=1
        continue
      fi
      return 1
    fi
    if [[ -n ${live[$name]} ]]; then
      [[ -n $id ]] || return 1
      [[ ${live[$name]} == "$id" ]] && continue
    fi

    # An alias outside L or a name bound to a different live replica.
    [[ $flags == slave && ${fields[role-reported]} == slave &&
       ${fields[master-link-status]} == ok && -n $id && -n ${live_ids[$id]} ]] || return 1
    [[ ${fields[info-refresh]} =~ ^[0-9]+$ ]] || return 1
    key="$s/$name"
    candidates[$key]=$id
    ages[$key]=${fields[info-refresh]}
  done
  # num-slaves also counts hidden replicas omitted from REPLICAS.
  [[ ${replica_count[$s]} == "${#seen[@]}" ]] || return 1
  for name in "${!live[@]}"; do [[ -n ${seen[$name]} ]] || return 1; done
  return 0
}

observe() {
  local s
  candidates=()
  ages=()
  stale_down=0
  verify_master && read_live_replicas && read_sentinel_ids || return 1
  for s in "${sentinels[@]}"; do
    check_peers "$s" || return 1
    read_replicas "$s" || return 1
  done
}

same_live_set() {
  local name
  (( ${#live[@]} == ${#initial_live[@]} )) || return 1
  for name in "${!live[@]}"; do
    [[ ${initial_live[$name]} == "${live[$name]}" ]] || return 1
  done
}

# Compare the whole candidate set, or just the final sample for one target.
same_candidates() {
  local max_age=$1 target=$2 key count=0
  for key in "${!expected[@]}"; do
    [[ -z $target || $key == "$target/"* ]] || continue
    [[ ${candidates[$key]} == "${expected[$key]}" ]] || return 1
    if (( max_age > 0 && ages[$key] >= max_age )); then return 1; fi
    count=$((count + 1))
  done
  (( count == ${#candidates[@]} ))
}

wait_stable() {
  local first=0 sampled key
  while now && (( clock < deadline )); do
    sampled=$clock
    if observe; then
      if (( ${#candidates[@]} == 0 )); then
        if (( stale_down == 0 )); then
          log_prune "skip: all replicas match"
          return 1
        fi
      elif (( first == 0 )); then
        initial_live=()
        expected=()
        for key in "${!live[@]}"; do initial_live[$key]=${live[$key]}; done
        for key in "${!candidates[@]}"; do expected[$key]=${candidates[$key]}; done
        now || return 1
        first=$clock
        pause_for 11 || break
        continue
      # Use the end of the first sample and start of the second. A fresh
      # INFO must have arrived across this gap, even with slow queries.
      elif (( sampled - first >= 1100 )) && same_live_set &&
           same_candidates "$(((sampled - first) * 10))" ""; then
        return 0
      fi
    fi
    first=0
    pause_for 5 || break
  done
  log_prune "skip: no stable view before deadline"
  return 1
}

# Never advance to another Sentinel until this one has rediscovered every
# peer and the exact address-to-process mapping, then persisted that view.
wait_converged() {
  local s=$1
  while pause_for 1; do
    candidates=()
    stale_down=0
    if read_master "$s" && read_sentinel_ids && check_peers "$s" &&
       read_replicas "$s" && (( ${#candidates[@]} == 0 && stale_down == 0 )); then
      return 0
    fi
  done
  return 1
}

reset_target() {
  local s=$1 attempt sampled peer
  for attempt in 1 2 3; do
    # query uses an exclusive start bound. Allow reads at exactly 260.00s.
    deadline=$((started + 26001))
    verify_lease || { log_prune "stop: lease lost or deadline reached"; return 1; }
    if ! observe || ! same_live_set || ! same_candidates 0 ""; then
      log_prune "stop: topology changed before $s"
      return 1
    fi

    if ! now || (( clock > started + 26000 )); then
      log_prune "stop: RESET deadline reached"
      return 1
    fi
    sampled=$clock
    candidates=()
    stale_down=0
    read_master "$s" || { log_prune "stop: $s primary not confirmed"; return 1; }
    if ! [[ ${fields[last-ok-ping-reply]} =~ ^[0-9]+$ && ${fields[down-after-milliseconds]} =~ ^[0-9]+$ ]] ||
       (( fields[last-ok-ping-reply] >= 2000 || fields[down-after-milliseconds] < 5000 )); then
      log_prune "stop: $s primary ping outside safety margin"
      return 1
    fi
    if ! read_replicas "$s" || ! same_candidates 11000 "$s"; then
      log_prune "stop: $s replicas changed or stale"
      return 1
    fi
    if ! now || (( clock > started + 26000 )); then
      log_prune "stop: RESET deadline reached"
      return 1
    fi
    if (( clock - sampled > 100 )); then continue; fi

    # Use the clock just checked. Include the command itself in the 25s
    # budget so a slow reply cannot push verification past 35s.
    deadline=$((clock + 2500))
    if ! send_query sentinel "$s" "${SENTINEL_SERVICE_PORT:-26379}" SENTINEL RESET "$master_name" || [[ $reply != 1 ]]; then
      log_prune "stop: $s RESET failed"
      return 1
    fi
    wait_converged "$s" || { log_prune "stop: $s did not converge"; return 1; }
    deadline=$((clock + 1000))
    if ! sentinel "$s" FLUSHCONFIG || [[ $reply != OK ]]; then
      log_prune "stop: $s FLUSHCONFIG failed"
      return 1
    fi
    for peer in "${sentinels[@]}"; do
      read_master "$peer" || { log_prune "stop: $peer primary not confirmed after reset"; return 1; }
    done
    log_prune "reset $s converged"
    return 0
  done
  log_prune "stop: $s primary sample too old after three attempts"
  return 1
}

prune_targets() {
  local s key target
  for s in "${sentinels[@]}"; do
    target=""
    for key in "${!expected[@]}"; do
      if [[ $key == "$s/"* ]]; then target=$s; break; fi
    done
    [[ -n $target ]] || continue
    reset_target "$s" || return 1
    for key in "${!expected[@]}"; do
      if [[ $key == "$s/"* ]]; then unset 'expected[$key]'; fi
    done
  done
}

# Keep the trap and all per-pass state private, including when sourced by
# ShellSpec. The startup path is best effort and always returns success.
prune_main() (
  local master_name=${VALKEY_COMPONENT_NAME:-} primary_host="" primary_port primary_id epoch
  local lease_name="valkey-sentinel-prune-$HOSTNAME" lease_fd lease_pid="" lease_id=""
  local clock started deadline reply cursor stale_down
  local -a sentinels rows
  local -A fields replica_count owners live live_ids candidates ages initial_live expected
  trap release_lease EXIT
  trap 'exit 0' TERM INT PIPE

  if (( $# )) || [[ -z ${SENTINEL_COMPONENT_NAME:-} || -z ${SENTINEL_POD_FQDN_LIST:-} ||
      ! $master_name =~ ^[a-zA-Z0-9._-]+$ || ! $HOSTNAME =~ ^[a-zA-Z0-9._-]+$ ]]; then
    log_prune "skip: arguments or missing configuration"
    exit 0
  fi
  IFS=, read -ra sentinels <<< "$SENTINEL_POD_FQDN_LIST"
  now || { log_prune "skip: no monotonic clock"; exit 0; }
  started=$clock
  wait_local_ready || { log_prune "skip: local instance not ready"; exit 0; }
  deadline=$((started + 20000))
  verify_master || { log_prune "skip: primary not confirmed"; exit 0; }
  acquire_lease || { log_prune "skip: no lease"; exit 0; }
  if wait_stable; then prune_targets || exit 0; fi
  exit 0
)

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

if (( $# == 0 )); then
  # shellcheck source=/dev/null
  source /scripts/common.sh || exit 0
fi
prune_main "$@"
exit 0
