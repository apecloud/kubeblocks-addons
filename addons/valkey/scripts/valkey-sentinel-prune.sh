#!/bin/bash
# Check once at startup, then patrol on the primary only. RESET discards
# the entire replica and peer view, so every entry must be accounted for.
# Never run this from memberLeave or a probe.

ut_mode="false"
PRUNE_DEAD_SDOWN_MS=${PRUNE_DEAD_SDOWN_MS:-60000}
PRUNE_INTERVAL_SEC=${PRUNE_INTERVAL_SEC:-60}
PRUNE_COOLDOWN_SEC=${PRUNE_COOLDOWN_SEC:-120}
PRUNE_BASE_BACKOFF_SEC=${PRUNE_BASE_BACKOFF_SEC:-120}
PRUNE_MAX_BACKOFF_SEC=${PRUNE_MAX_BACKOFF_SEC:-900}
PRUNE_RESOLV_CONF=${PRUNE_RESOLV_CONF:-/etc/resolv.conf}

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

format_duration() {
  local limit=$1
  if (( limit % 100 == 0 )); then
    duration=$((limit / 100))
  else
    printf -v duration '%d.%02d' "$((limit / 100))" "$((limit % 100))"
  fi
}

# The lease reader is the only long-lived connection. Its stdin stays open
# until the pass exits, bounded by the daemon's timeout 300.
prune_cli() {
  local mode=$1 host=$2 port=$3 password=${VALKEY_DEFAULT_PASSWORD:-} limit=300 duration
  shift 3
  local -a cmd=(valkey-cli --no-auth-warning --raw -h "$host" -p "$port") tls=()
  if [[ $mode == sentinel ]]; then password=${SENTINEL_PASSWORD:-}; fi
  # Older clients read REDISCLI_AUTH. An empty value still requests AUTH.
  unset VALKEYCLI_AUTH REDISCLI_AUTH
  if [[ -n $password ]]; then
    export VALKEYCLI_AUTH="$password" REDISCLI_AUTH="$password"
  fi
  read -ra tls <<< "${VALKEY_CLI_TLS_ARGS:-}"
  cmd+=("${tls[@]}")
  if [[ $mode == lease ]]; then
    exec "${cmd[@]}"
  fi
  if [[ -n ${deadline:-} ]] && (( deadline - clock < limit )); then
    limit=$((deadline - clock))
  fi
  (( limit > 0 )) || return 1
  format_duration "$limit"
  # Replace the command substitution shell. Otherwise TERM can orphan
  # timeout before it reaps the CLI, even within the same process group.
  exec timeout --foreground "$duration" "${cmd[@]}" "$@"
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

verify_primary() {
  query data "$primary_host" "$primary_port" INFO server replication || return 1
  [[ $reply =~ (^|$'\n')role:master($|$'\n') &&
     $reply =~ (^|$'\n')run_id:([[:xdigit:]]+)($|$'\n') && ${BASH_REMATCH[2]} == "$primary_id" ]]
}

verify_master() {
  local s
  for s in "${sentinels[@]}"; do read_master "$s" || return 1; done
  verify_primary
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
  verify_lease || { pause_for 10 && verify_lease; }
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
  (( ${#live[@]} >= 1 )) && [[ $connected == "${#live[@]}" ]]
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

# Only trust NXDOMAIN from a resolver that can resolve the live primary
# in the same address family. No search domains, resolver cache or dig.
probe_dns_nxdomain() {
  local duration
  local -a timer=()
  command -v perl >/dev/null && [[ -r $PRUNE_RESOLV_CONF ]] || return 1
  if [[ -n ${deadline:-} ]]; then
    now && (( clock < deadline )) || return 1
    format_duration "$((deadline - clock))"
    timer=(timeout --foreground "$duration")
  fi
  "${timer[@]}" perl - "$PRUNE_RESOLV_CONF" "$1" "$2" 2>/dev/null <<'PERL' || return 1
use strict;
use IO::Socket::IP;
my ($path, $primary, $target) = @ARGV;
open my $conf, "<", $path or exit 1;

sub qname {
    my ($name) = @_;
    my $wire = "";
    for my $label (split /\./, $name, -1) {
        exit 1 unless length($label) >= 1 && length($label) <= 63;
        $wire .= pack("C/a", $label);
    }
    exit 1 unless length($wire) && length($wire) < 255;
    return $wire . "\0";
}

sub lookup {
    my ($host, $port, $name, $type) = @_;
    my $question = qname($name) . pack("nn", $type, 1);
    for (1..3) {
        # A fresh connected UDP socket and ID isolate late replies on retries.
        my $sock = IO::Socket::IP->new(PeerHost => $host, PeerPort => $port, Proto => "udp") or return;
        my $id = int rand 65536;
        $sock->send(pack("n6", $id, 0x0100, 1, 0, 0, 0) . $question) or return;
        my $ready = "";
        vec($ready, fileno($sock), 1) = 1;
        next unless select($ready, undef, undef, 0.8) > 0;
        defined $sock->recv(my $reply, 65535) or return;
        return if length($reply) < 12;
        my ($rid, $flags, $qd, $answers) = unpack("n4", $reply);
        # QR=1, OPCODE=0, TC=0, and the entire original question echoed.
        return unless $rid == $id && ($flags & 0xfa00) == 0x8000 && $qd == 1;
        return unless lc(substr($reply, 12, length $question)) eq lc($question);
        return ($flags & 15, $answers);
    }
    return;
}

my $servers = 0;
while (<$conf>) {
    next unless /^\s*nameserver\s+(\S+)/;
    last if ++$servers > 3;
    my ($host, $port) = ($1, 53);
    if ($host =~ /^\[([^\]]+)\]:(\d+)$/ || $host =~ /^([\d.]+):(\d+)$/) {
        ($host, $port) = ($1, $2);
    }
    my $type = 1;
    my ($rc, $answers) = lookup($host, $port, $primary, $type);
    if (defined $rc && $rc == 0 && !$answers) {
        $type = 28;
        ($rc, $answers) = lookup($host, $port, $primary, $type);
    }
    next unless defined $rc && $rc == 0 && $answers;
    ($rc, $answers) = lookup($host, $port, $target, $type);
    next unless defined $rc;
    exit 1 if $rc == 0;
    exit 0 if $rc == 3 && !$answers;
}
exit 1;
PERL
  [[ -z ${deadline:-} ]] || { now && (( clock <= deadline )); }
}

confirmed_dead() {
  local mode=$1 primary_fqdn=${primary_host%.} entry_host=${fields[ip]%.}
  local primary_label=${primary_fqdn%%.*} headless_domain=${primary_fqdn#*.} label=${entry_host%%.*}
  local pod_label='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
  [[ ${fields[s-down-time]} =~ ^[0-9]+$ ]] && (( 10#${fields[s-down-time]} >= dead_sdown_ms )) || return 1
  # Compare suffixes literally, including custom cluster domains. Numeric
  # NodePort/LB addresses must never be submitted for a deletion check.
  [[ $primary_label =~ $pod_label && $headless_domain == "$master_name-headless."* &&
     ${headless_domain#"$master_name-headless."} =~ ^[a-zA-Z0-9.-]+$ &&
     $label =~ $pod_label && $label != "$primary_label" && ${entry_host#*.} == "$headless_domain" &&
     ${fields[port]} =~ ^[1-9][0-9]*$ && ${fields[name]} == "${fields[ip]}:${fields[port]}" ]] || return 1

  if [[ $mode != fast && -z ${dns_confirmed[$entry_host]} ]]; then
    probe_dns_nxdomain "$primary_fqdn" "$entry_host" || return 1
    dns_confirmed[$entry_host]=1
  fi
}

# RESET forgets every entry. Reject the whole view if any replica is
# unaccounted for. Retry during discovery, but stop on a failed pre-RESET check.
read_replicas() {
  local s=$1 mode=${2:-full} name id flags key
  local -A seen=()
  records "$s" REPLICAS || return 1
  while (( cursor < ${#rows[@]} )); do
    next_record || return 1
    name=${fields[name]}
    flags=${fields[flags]}
    id=${fields[runid]}
    [[ -z ${seen[$name]} && -n $flags ]] || return 1
    seen[$name]=1
    key="$s/$name"
    if [[ $flags == s_down,slave || $flags == s_down,slave,disconnected ]]; then
      [[ -z ${live[$name]} ]] && confirmed_dead "$mode" || return 1
      candidates[$key]=dead
      continue
    fi
    if [[ -n $id && ${live[$name]} == "$id" ]]; then
      [[ ,$flags, =~ ,(s_down|o_down|disconnected|reconf_[^,]*|promoted), ]] && return 1
      continue
    fi

    # An alias outside L or a name bound to a different live replica.
    [[ $flags == slave && ${fields[role-reported]} == slave &&
       ${fields[master-link-status]} == ok && -n $id && -n ${live_ids[$id]} ]] || return 1
    [[ ${fields[info-refresh]} =~ ^[0-9]+$ ]] || return 1
    candidates[$key]="imposter:$id"
    ages[$key]=${fields[info-refresh]}
  done
  # num-slaves also counts hidden replicas omitted from REPLICAS.
  [[ ${replica_count[$s]} == "${#seen[@]}" ]] || return 1
  for name in "${!live[@]}"; do [[ -n ${seen[$name]} ]] || return 1; done
  return 0
}

# Fast checks must match the previously confirmed set or be completely clean.
read_replicas_fast() {
  read_replicas "$1" fast
}

observe() {
  local s
  local -A dns_confirmed=()
  candidates=()
  ages=()
  verify_master && read_live_replicas && read_sentinel_ids || return 1
  for s in "${sentinels[@]}"; do
    check_peers "$s" || return 1
    read_replicas "$s" || return 1
  done
}

same_live_set() {
  local name
  (( ${#live[@]} >= 1 && ${#live[@]} == ${#initial_live[@]} )) || return 1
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
    if [[ ${expected[$key]} == imposter:* ]] && (( max_age > 0 && ages[$key] >= max_age )); then return 1; fi
    count=$((count + 1))
  done
  (( count == ${#candidates[@]} ))
}

confirm_candidates() {
  local first sampled key
  observe && (( ${#live[@]} >= 1 && ${#candidates[@]} > 0 )) || return 1
  for key in "${!live[@]}"; do initial_live[$key]=${live[$key]}; done
  for key in "${!candidates[@]}"; do expected[$key]=${candidates[$key]}; done
  # Measure from the end of the first sample to the start of the second.
  # Never wait for discovery or retry a changing view while holding the lease.
  now || return 1
  first=$clock
  pause_for 11 || return 1
  sampled=$clock
  observe && (( sampled - first >= 1100 )) && same_live_set &&
    same_candidates "$(((sampled - first) * 10))" ""
}

# Never advance to another Sentinel until this one has rediscovered every
# peer and the exact address-to-process mapping, then persisted that view.
wait_converged() {
  local s=$1
  while pause_for 1; do
    candidates=()
    if read_master "$s" && read_sentinel_ids && check_peers "$s" &&
       read_replicas_fast "$s" && (( ${#candidates[@]} == 0 )); then
      return 0
    fi
  done
  return 1
}

reset_target() {
  local s=$1 attempt sampled peer
  for ((attempt=1; attempt<=3; attempt++)); do
    # query uses an exclusive start bound. Allow reads at exactly 260.00s.
    deadline=$((started + 26001))
    if ! observe || (( ${#live[@]} < 1 )) || ! same_live_set || ! same_candidates 0 ""; then
      log_prune "stop: topology changed before $s"
      return 1
    fi
    verify_lease || { log_prune "stop: lease lost or deadline reached"; return 1; }

    if ! now || (( clock > started + 26000 )); then
      log_prune "stop: RESET deadline reached"
      return 1
    fi
    sampled=$clock
    candidates=()
    read_master "$s" || { log_prune "stop: $s primary not confirmed"; return 1; }
    if ! [[ ${fields[last-ok-ping-reply]} =~ ^[0-9]+$ && ${fields[down-after-milliseconds]} =~ ^[0-9]+$ ]] ||
       (( fields[last-ok-ping-reply] >= 2000 || fields[down-after-milliseconds] < 5000 )); then
      log_prune "stop: $s primary ping outside safety margin"
      return 1
    fi
    if ! verify_primary || ! read_live_replicas || ! same_live_set; then
      log_prune "stop: primary live replicas changed before $s"
      return 1
    fi
    if ! read_replicas_fast "$s" || ! same_candidates 11000 "$s"; then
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

read_configuration() {
  master_name=${VALKEY_COMPONENT_NAME:-}
  IFS=, read -ra sentinels <<< "${SENTINEL_POD_FQDN_LIST:-}"
  if (( ${#sentinels[@]} < 3 )) || [[ -z ${SENTINEL_COMPONENT_NAME:-} ||
      ! $master_name =~ ^[a-zA-Z0-9._-]+$ || ! ${HOSTNAME:-} =~ ^[a-zA-Z0-9._-]+$ ]]; then
    log_prune "skip: arguments or missing configuration"
    return 1
  fi
}

skip_pass() {
  if [[ $mode == startup ]]; then log_prune "skip: $1"; fi
  exit 0
}

# Run in the Bash monitored by timeout so it can reap the lease on exit.
prune_pass_run() {
  local mode=$1 master_name primary_host="" primary_port primary_id epoch
  local lease_name="valkey-sentinel-prune-$HOSTNAME" lease_fd lease_pid="" lease_id=""
  local clock started deadline reply cursor dead_sdown_ms=$PRUNE_DEAD_SDOWN_MS
  local -a sentinels rows
  local -A fields replica_count owners live live_ids candidates ages initial_live expected
  read_configuration || exit 0
  if (( dead_sdown_ms < 30000 )); then dead_sdown_ms=30000; fi
  trap release_lease EXIT
  trap 'exit 0' TERM INT PIPE

  now || skip_pass "no monotonic clock"
  started=$clock
  case "$mode" in
    startup)
      wait_local_ready || skip_pass "local instance not ready"
      deadline=$((clock + 3000))
      until observe; do
        pause_for 3 || skip_pass "no stable view before deadline"
        # A failed discovery may have seen only part of an epoch change.
        primary_host=""
      done ;;
    patrol)
      deadline=$((clock + 1500))
      query data 127.0.0.1 "${SERVICE_PORT:-6379}" INFO replication &&
        [[ $reply =~ (^|$'\n')role:master($|$'\n') ]] || exit 0
      observe || exit 0 ;;
    *) exit 0 ;;
  esac
  (( ${#candidates[@]} > 0 )) || skip_pass "all replicas match"
  if ! now || (( clock >= deadline )); then skip_pass "observation deadline reached"; fi
  deadline=$((clock + 3500))
  acquire_lease || skip_pass "no lease"
  confirm_candidates || skip_pass "no stable view under lease"
  log_prune "lease: acquired id=$lease_id"
  prune_targets || exit 20
  exit 10
}

# Direct unit-test calls need their own process for the pass's traps and exit.
prune_pass() ( prune_pass_run "$@" )

prune_daemon() {
  local mode=startup child="" rc fail_streak=0 next_sleep i
  read_configuration || return 0
  # Use interruptible waits for both the pass and the (potentially long)
  # backoff. The timeout process forwards TERM to the pass's process group.
  trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true; exit 0' TERM INT
  while :; do
    _VALKEY_PRUNE_PASS_MODE=$mode timeout 300 "$0" &
    child=$!
    rc=0
    wait "$child" || rc=$?
    case "$rc" in
      0) next_sleep=$PRUNE_INTERVAL_SEC ;;
      10) fail_streak=0; next_sleep=$PRUNE_COOLDOWN_SEC ;;
      *)
        fail_streak=$((fail_streak + 1))
        next_sleep=$PRUNE_BASE_BACKOFF_SEC
        for ((i=1; i<fail_streak && next_sleep<PRUNE_MAX_BACKOFF_SEC; i++)); do
          next_sleep=$((next_sleep * 2))
        done
        if (( next_sleep > PRUNE_MAX_BACKOFF_SEC )); then next_sleep=$PRUNE_MAX_BACKOFF_SEC; fi
        log_prune "stop: $mode rc=$rc failures=$fail_streak backoff=${next_sleep}s" ;;
    esac
    mode=patrol
    sleep "$next_sleep" &
    child=$!
    wait "$child" || return 0
  done
}

prune_main() {
  if (( $# > 0 )); then
    log_prune "skip: arguments or missing configuration"
    return 0
  fi
  if [[ -n ${_VALKEY_PRUNE_PASS_MODE:-} ]]; then
    prune_pass_run "$_VALKEY_PRUNE_PASS_MODE"
  elif [[ $ut_mode == true ]]; then
    prune_pass startup
  else
    prune_daemon
  fi
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

# A non-interactive '&' starts Bash with INT ignored, which trap cannot
# undo. Restore the default before re-entering the daemon with the same PID.
if (( $# == 0 )) && [[ -z ${_VALKEY_PRUNE_PASS_MODE:-} && -z ${_VALKEY_PRUNE_SIGINT_READY:-} ]] &&
   command -v perl >/dev/null; then
  export _VALKEY_PRUNE_SIGINT_READY=1
  exec perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or exit 127' "${BASH:-/bin/bash}" "$0"
fi
unset _VALKEY_PRUNE_SIGINT_READY

if (( $# == 0 )); then
  # shellcheck source=/dev/null
  source /scripts/common.sh || exit 0
fi
prune_main "$@"
