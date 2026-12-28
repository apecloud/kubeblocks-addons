#!/bin/bash

# Parse the public combined-variable contract:
#   shard-name=fqdn1,fqdn2;other-shard=fqdn3,fqdn4
# Output is sorted "shard-name fqdn1,fqdn2" records.
parse_shard_fqdn_map() {
  local raw="${ALL_SHARDS_POD_FQDN_MAP:-}" entry shard fqdns
  local expected_raw="${ALL_SHARDS_COMPONENT_SHORT_NAMES:-}" expected_entry expected_shard
  local expected="|" seen="|" seen_fqdns="|" output="" fqdn
  local expected_count=0 map_count=0
  local entries=() expected_entries=() _fqdns=()

  if [ -z "${raw}" ]; then
    classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP is empty (roster unknown)"
    return 1
  fi
  if [ -z "${expected_raw}" ]; then
    classify shard-roster no "ALL_SHARDS_COMPONENT_SHORT_NAMES is empty (roster identity unknown)"
    return 1
  fi
  if [[ "$expected_raw" == *, ]]; then
    classify shard-roster no "empty entry in ALL_SHARDS_COMPONENT_SHORT_NAMES"
    return 1
  fi
  IFS=',' read -ra expected_entries <<< "${expected_raw}"
  for expected_entry in "${expected_entries[@]}"; do
    case "${expected_entry}" in
      *:*) expected_shard="${expected_entry%%:*}" ;;
      *)
        classify shard-roster no "malformed ALL_SHARDS_COMPONENT_SHORT_NAMES entry '${expected_entry}'"
        return 1 ;;
    esac
    if [ -z "${expected_shard}" ]; then
      classify shard-roster no "empty shard key in ALL_SHARDS_COMPONENT_SHORT_NAMES"
      return 1
    fi
    case "${expected}" in
      *"|${expected_shard}|"*)
        classify shard-roster no "duplicate shard ${expected_shard} in ALL_SHARDS_COMPONENT_SHORT_NAMES"
        return 1 ;;
    esac
    expected="${expected}${expected_shard}|"
    expected_count=$((expected_count + 1))
  done
  case "${raw}" in
    ';'*|*';'|*';;'*)
      classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP has an empty shard entry"
      return 1 ;;
  esac
  IFS=';' read -ra entries <<< "${raw}"
  for entry in "${entries[@]}"; do
    case "${entry}" in
      *=*) ;;
      *)
        classify shard-roster no "malformed ALL_SHARDS_POD_FQDN_MAP entry '${entry}'"
        return 1 ;;
    esac
    shard="${entry%%=*}"
    fqdns="${entry#*=}"
    if ! [[ $shard =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
      classify shard-roster no "invalid shard name '${shard}' in ALL_SHARDS_POD_FQDN_MAP"
      return 1
    fi
    case "${fqdns}" in
      ''|*=*|','*|*','|*',,'*)
        classify shard-roster no "shard ${shard} has an invalid or empty FQDN list"
        return 1 ;;
    esac
    case "${seen}" in
      *"|${shard}|"*)
        classify shard-roster no "duplicate shard ${shard} in ALL_SHARDS_POD_FQDN_MAP"
        return 1 ;;
    esac
    case "${expected}" in
      *"|${shard}|"*) ;;
      *)
        classify shard-roster no "unexpected shard ${shard} in ALL_SHARDS_POD_FQDN_MAP"
        return 1 ;;
    esac
    seen="${seen}${shard}|"
    map_count=$((map_count + 1))
    IFS=',' read -ra _fqdns <<< "${fqdns}"
    for fqdn in "${_fqdns[@]}"; do
      if ! [[ $fqdn =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]; then
        classify shard-roster no "shard ${shard} has malformed FQDN '${fqdn}'"
        return 1
      fi
      case "${seen_fqdns}" in
        *"|${fqdn}|"*)
          classify shard-roster no "duplicate FQDN ${fqdn} in ALL_SHARDS_POD_FQDN_MAP"
          return 1 ;;
      esac
      seen_fqdns="${seen_fqdns}${fqdn}|"
    done
    output="${output}${shard} ${fqdns}"$'\n'
  done
  if [ "${map_count}" -ne "${expected_count}" ]; then
    classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP is incomplete: expected ${expected_count} shards, got ${map_count}"
    return 1
  fi
  printf '%s' "${output}" | LC_ALL=C sort
}

# Shared by the three membership actions. Handle the CLI status before
# parsing stdout, including the case where a broken connection returned
# only the beginning of a topology.
classify() {
  printf 'action=%s phase=%s retry_safe=%s detail=%s\n' "${action:-cluster}" "$1" "$2" "$3" >&2
  return 1
}

# Prefix the process directly. Using "env NAME=value" would expose the
# assignment in env's own argv. Never trace credential expansion.
command_on() {
  local endpoint=$1
  shift
  set +x
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] || return 1
  VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" timeout 5 valkey-cli --raw --no-auth-warning \
    -h "$endpoint" -p "$SERVICE_PORT" "$@" 2>/dev/null
}

cluster_cli() {
  set +x
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] || return 1
  # Bound each connection during initial cluster creation.
  VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" valkey-cli --no-auth-warning -t 2 --cluster "$@" 2>/dev/null
}

command_ok() {
  local reply
  reply=$(command_on "$@") && [[ "${reply%$'\r'}" == OK ]]
}

host_resolves() {
  command -v getent >/dev/null 2>&1 || return 0
  getent hosts "$1" >/dev/null 2>&1
}

# Return state, assigned slots and known nodes together from a single view.
cluster_info() {
  local response key value state="" assigned="" known=""
  response=$(command_on "$1" CLUSTER INFO) || return 1
  while IFS=: read -r key value; do
    case "$key" in
      cluster_state) state=${value%$'\r'} ;;
      cluster_slots_assigned) assigned=${value%$'\r'} ;;
      cluster_known_nodes) known=${value%$'\r'} ;;
    esac
  done <<< "$response"
  [[ $state == ok || $state == fail ]] && [[ $assigned =~ ^[0-9]{1,5}$ ]] &&
    [[ $known =~ ^[1-9][0-9]*$ ]] && [ "$assigned" -le 16384 ] || return 1
  printf '%s %s %s\n' "$state" "$assigned" "$known"
}

# Normalize CLUSTER NODES to whitespace-separated fields:
# id, announced hostname, role, parent, owned slots, healthy, myself, open.
# FQDN equality must be exact. An IP address may contain colons and the
# hostname may be followed by auxiliary fields in newer engines.
read_view() {
  local response
  response=$(command_on "$1" CLUSTER NODES) || return 1
  parse_view "$response" "${2:-}" "$1"
}

# Planning and slot selection must use the same CLUSTER NODES snapshot.
parse_view() {
  LC_ALL=C awk -v complete="${2:-}" -v expected="${3:-}" '
    function flag(name) { return index("," $3 ",", "," name ",") > 0 }
    { sub(/\r$/, "") }
    NF == 0 { next }
    NF < 8 || seen[$1]++ || $7 !~ /^[0-9]+$/ || $8 !~ /^(dis)?connected$/ { exit 1 }
    {
      split($2, addr, ",")
      host=addr[2]
      if (!host) { host=addr[1]; sub(/:[0-9]+@.*/, "", host) }
      if (!host || (flag("noaddr") && !addr[2] &&
          (host ~ /^[0-9.]+$/ || (host ~ /:/ && host ~ /^[0-9A-Fa-f:.]+$/)))) host="-"
      me=flag("myself")
      if (me && expected != "" && host != expected) exit 1
      selves+=me
      role=flag("master") ? "master" : (flag("slave") ? "slave" : "unknown")
      if (flag("master") && flag("slave")) exit 1
      if (role=="unknown" && !flag("handshake") && !flag("noaddr")) exit 1
      healthy=($8=="connected" && !flag("fail") && !flag("fail?") && !flag("handshake") && !flag("noaddr"))
      slots=0
      open=0
      for (i=9; i<=NF; i++) {
        if ($i ~ /^\[.*\]$/) { open=1; continue }
        if ($i !~ /^[0-9]+(-[0-9]+)?$/) exit 1
        n=split($i, bounds, "-")
        start=bounds[1]+0
        last=bounds[n]+0
        if (start > last || last > 16383) exit 1
        # Destructive cleanup requires exact coverage. Counting alone
        # would miss a duplicate range accompanied by a gap.
        if (complete) {
          for (slot=start;slot<=last;slot++) if (occupied[slot]++) exit 1
        }
        slots+=last-start+1
      }
      if (slots>16384 || (slots && role!="master")) exit 1
      print $1, host, role, $4, slots, healthy, me, open
    }
    END { if (selves != 1) exit 1 }
  ' <<< "$1"
}

migration_deadline() {
  local budget=${VALKEY_CLUSTER_SOFT_DEADLINE:-20} decimal='^[0-9]+$'
  if ! [[ $budget =~ $decimal ]] || (( 10#$budget <= 0 )); then budget=20; fi
  echo "$((SECONDS + 10#$budget))"
}

# Only slot numbers in a validated raw view describe ownership.
node_slot_ranges() {
  awk -v id="$2" '$1==id {
    sub(/\r$/, "")
    for (i=9;i<=NF;i++) {
      if ($i ~ /^\[/) continue
      n=split($i,b,"-")
      print b[1], b[n]
    }
  }' <<< "$1" | LC_ALL=C sort -k1,1n
}

# Compare slots, not counts. A different job may have filled the same
# number of slots on the intended target.
remaining_slots() {
  awk '
    NF==3 {
      for (j=$1+0;j<=$2;j++) {want[j]=$3; left++}
      next
    }
    $3 ~ /(^|,)master(,|$)/ {
      sub(/\r$/, "")
      for (i=9;i<=NF;i++) {
        if ($i ~ /^\[/) continue
        n=split($i,b,"-")
        for (j=b[1]+0;j<=b[n];j++) if (want[j]==$1) left--
      }
    }
    END {print left+0}
  ' <<< "$1
$2"
}

# The raw reply contains nested ranges and potentially empty messages.
# Read fields by name, and ignore jobs for destinations outside this plan.
migration_status() {
  awk -v targets="$1" '
    function emit() {
      if (target && index(" " targets " ", " " target " "))
        printf " state=%s message=%s", state, message
    }
    { sub(/\r$/, "") }
    $0=="name" {emit(); target=state=message=""; next}
    $0=="target_node" || $0=="target" {getline target; sub(/\r$/, "", target); next}
    $0=="state" {getline state; sub(/\r$/, "", state); next}
    $0=="message" {getline message; sub(/\r$/, "", message)}
    END {emit()}
  '
}

# plan records: start end target-id. One group per target, one request
# per source. The server owns the jobs across action retries.
migrate_to_plan() {
  set +x
  local via=$1 topology=$2 source=$3 id=$4 plan=$5 deadline=$6
  local targets peer host view start end target reply raw remaining jobs
  local args=()
  targets=$(awk '!seen[$3]++ {printf "%s%s", sep, $3; sep=" "}' <<< "$plan")
  for peer in "$id" $targets; do
    host=$source
    if [ "$peer" != "$id" ]; then
      host=$(awk -v id="$peer" '$1==id {print $2}' <<< "$topology")
    fi
    if [ -z "$host" ] || [ "$host" = - ] || ! view=$(read_view "$host" 2>/dev/null); then
      classify migrate-read yes "cannot read $peer"
      return 1
    fi
    if awk '$7 && $8 {open=1} END {exit !open}' <<< "$view"; then
      classify manual-migration no "open slots on $peer"
      return 1
    fi
    if ! awk -v id="$peer" '$7 && $1==id && $3=="master" {found=1} END {exit !found}' <<< "$view"; then
      classify migrate-read yes "cannot confirm master $peer"
      return 1
    fi
    if [ "$peer" = "$id" ]; then continue; fi
    args+=(SLOTSRANGE)
    while read -r start end target; do
      if [ "$peer" = "$target" ]; then args+=("$start" "$end"); fi
    done <<< "$plan"
    args+=(NODE "$peer")
  done

  reply=$(command_on "$source" CLUSTER MIGRATESLOTS "${args[@]}" 2>/dev/null) || true
  case "${reply%$'\r'}" in
    OK|*"I am already migrating slot"*) ;;
    *manually*) classify manual-migration no "open slots on $id"; return 1 ;;
    *)
      if [[ -n "${VALKEY_DEFAULT_PASSWORD:-}" && "$reply" == *"$VALKEY_DEFAULT_PASSWORD"* ]]; then reply=redacted; fi
      classify migrate-start yes "${reply:0:200}"
      return 1 ;;
  esac

  remaining=$(remaining_slots "$plan" "")
  while :; do
    if raw=$(command_on "$via" CLUSTER NODES 2>/dev/null) && parse_view "$raw" complete >/dev/null; then
      remaining=$(remaining_slots "$plan" "$raw")
      if (( remaining == 0 )); then return 0; fi
    fi
    if (( SECONDS >= deadline )); then break; fi
    sleep 1
  done
  jobs=$(command_on "$source" CLUSTER GETSLOTMIGRATIONS 2>/dev/null | migration_status "$targets")
  if [[ -n "${VALKEY_DEFAULT_PASSWORD:-}" && "$jobs" == *"$VALKEY_DEFAULT_PASSWORD"* ]]; then jobs=" redacted"; fi
  classify progress yes "remaining=$remaining${jobs:0:200}"
}

# Compare actual replication edges to KubeBlocks membership, regardless
# of ordinal. A promoted replica and the former primary still share a shard.
# A missing node, or a new master with no parent, is not proof of migration.
check_replica_shards() {
  local topology=$1 only="${2:-}" conflict
  conflict=$(awk -v map="${ALL_SHARDS_POD_FQDN_MAP:-}" -v only="$only" \
    -v current="$CURRENT_SHARD_POD_FQDN_LIST" -v name="$CURRENT_SHARD_COMPONENT_SHORT_NAME" '
    BEGIN {
      n=split(map, entries, ";")
      for (i=1;i<=n;i++) {
        split(entries[i], pair, "=")
        m=split(pair[2], pods, ",")
        for (j=1;j<=m;j++) shard[pods[j]]=pair[1]
      }
      # An action can include a new ordinal before the combined map does.
      n=split(current, pods, ",")
      for (i=1;i<=n;i++) shard[pods[i]]=name
    }
    $3=="master" {master[$1]=$2}
    $3=="slave" && (!only || $2==only) {replicas[++k]=$2; parents[k]=$4}
    END {
      for (i=1;i<=k;i++) {
        replica=replicas[i]
        host=master[parents[i]]
        if ((replica in shard) && (host in shard) && shard[replica]!=shard[host]) {
          print replica " in " shard[replica] " replicates " host " in " shard[host]
          break
        }
      }
    }' <<< "$topology") || { classify binding-view yes "cannot inspect shard bindings"; return 1; }
  if [ -n "$conflict" ]; then
    classify cross-shard no "$conflict"
    return 1
  fi
}

# Select exactly one healthy, connected in-shard master. Only a new shard
# awaiting its first slots may pass "empty" as the third argument.
shard_master() {
  awk -v pods=",$2," -v allow_empty="${3:-}" '
    index(pods, "," $2 ",") && $3=="master" && ($5>0 || allow_empty=="empty") {
      count++
      if ($6) owner=$1 " " $2 " " $5
    }
    END { if (count!=1 || !owner) exit 1; print owner }
  ' <<< "$1"
}

replica_bound() {
  awk -v host="$2" -v parent="$3" -v id="${4:-}" '
    $2==host || (id!="" && $1==id) {
      count++
      valid=($2==host && (id=="" || $1==id) && $3=="slave" && $4==parent && $6)
    }
    END {exit !(count==1 && valid)}
  ' <<< "$1"
}

# Cancellation before memberJoin completes can delete the PVC without a
# leave. Only an isolated replacement may displace a dead, slotless ID.
forget_stale_replica() {
  local via=$1 target=$2 target_id=$3 topology=$4 own=$5 stale_id
  local raw_map="${ALL_SHARDS_POD_FQDN_MAP:-}"
  local configured=",$CURRENT_SHARD_POD_FQDN_LIST," entry pod view out
  local peers=() ghosts=() seen="," id slots healthy
  if ! awk -v id="$target_id" '
       {ok=($7 && $1==id && $3=="master" && $5==0 && $6 && !$8)}
       END {exit !(NR==1 && ok)}' <<< "$own" ||
     ! stale_id=$(awk -v host="$target" -v id="$target_id" '
       $1==id {known=1}
       $2==host {n++; old=$1; dead=($5==0 && !$6 && !$8)}
       {parents[$4]=1}
       END {
         if (known || n!=1 || !dead || (old in parents)) exit 1
         print old
       }' <<< "$topology"); then
    classify join-stale yes "cannot prove safe replacement of $target via $via"
    return 1
  fi

  # Only the observed nodes participate. The lists distinguish vanished
  # shards from configured peers that are temporarily unreachable.
  while IFS= read -r entry; do
    configured+="${entry#*=},"
  done <<< "${raw_map//;/$'\n'}"
  while read -r id pod _ _ slots healthy _; do
    [[ "$id" != "$stale_id" && "$pod" != "$via" ]] || continue
    if [ "$pod" = - ]; then
      classify join-stale yes "unknown peer address via $via"
      return 1
    fi
    if [[ "$configured" != *",$pod,"* && "$slots" == 0 && "$healthy" == 0 ]] && ! host_resolves "$pod"; then
      ghosts+=("$pod")
    elif [[ "$seen" != *",$pod,"* ]]; then
      peers+=("$pod")
      seen+="$pod,"
    fi
  done <<< "$topology"
  # Send the last explicit FORGET to the observer. Gossip may reach it first.
  peers+=("$via")
  # Peers may know only the IP for the old ID the observer matched by hostname.
  for pod in "${peers[@]}"; do
    if ! view=$(read_view "$pod") ||
       ! LC_ALL=C awk -v id="$target_id" -v old="$stale_id" -v host="$target" '
         function is_ip(h,    n, i, o) {
           if (h ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
             n=split(h, o, ".")
             for (i=1; i<=n; i++) if (o[i]+0 > 255) return 0
             return 1
           }
           return (h ~ /:/ && h ~ /^[0-9A-Fa-f:.]+$/ && split(h, o, ":") >= 3)
         }
         $1==id || $4==old || ($2==host && $1!=old) {exit 1}
         $1==old && (($2!=host && $2!="-" && !is_ip($2)) || $5 || $6 || $8) {exit 1}
       ' <<< "$view"; then
      classify join-stale yes "cannot rule out conflicting state on $pod"
      return 1
    fi
  done
  for pod in "${peers[@]}"; do
    out=$(command_on "$pod" CLUSTER FORGET "$stale_id") || out=""
    case "${out%$'\r'}" in
      OK|*"Unknown node"*) ;;
      *) classify join-forget yes "failed to forget $stale_id on $pod"; return 1 ;;
    esac
  done
  for pod in "${peers[@]}"; do
    if ! view=$(read_view "$pod") ||
       ! awk -v old="$stale_id" -v host="$target" '$1==old || $2==host {exit 1}' <<< "$view"; then
      classify join-forget yes "cannot confirm absence of $stale_id and $target on $pod"
      return 1
    fi
  done
  if [ "${#ghosts[@]}" -gt 0 ]; then
    for pod in "${ghosts[@]}"; do
      if host_resolves "$pod"; then
        classify join-forget yes "$pod is resolvable again"
        return 1
      fi
    done
  fi
  printf '%s\n' "$view"
}

# Match by both hostname and ID, refusing duplicates of either.
slotless_target() {
  awk -v host="$2" -v id="$3" '
    $2==host || $1==id {n++; ok=($1==id && $2==host && $5==0 && $6 && !$8)}
    END {exit !(n==1 && ok)}' <<< "$1"
}

# Use one authenticated snapshot for identity and the numeric MEET endpoint.
# A partial handshake may already have taught the target some of our IDs.
meet_isolated_node() {
  local via=$1 target=$2 topology=$3 check_empty=${4:-}
  local raw own target_id endpoint ip port cport size deadline src
  if ! raw=$(command_on "$target" CLUSTER NODES) || ! own=$(parse_view "$raw" "" "$target"); then
    classify join-view yes "cannot verify $target"
    return 1
  fi
  target_id=$(awk '$7 && $3=="master" && !$5 && $6 && !$8 {print $1}' <<< "$own") || return 1
  if [ -z "$target_id" ] || ! endpoint=$(LC_ALL=C awk '
    function is_ip(h,    i, octets) {
      if (h ~ /:/) return h ~ /^[0-9A-Fa-f:.]+$/ && h !~ /:::/ && split(h, octets, ":") >= 3
      if (split(h, octets, ".") != 4) return 0
      for (i=1; i<=4; i++) if (octets[i] !~ /^[0-9]+$/ || octets[i]+0 > 255) return 0
      return 1
    }
    NR==FNR {known[$1]=1; next}
    NF==0 {next}
    $3 !~ /(^|,)myself(,|$)/ {
      if ($3 !~ /(^|,)handshake(,|$)/ && !($1 in known)) exit 1
      next
    }
    {
      split($2, addr, ",")
      if (!match(addr[1], /:[0-9]+@[0-9]+$/)) exit 1
      ip=substr(addr[1], 1, RSTART-1)
      split(substr(addr[1], RSTART+1), ports, "@")
      if (!is_ip(ip) || ports[1]<1 || ports[1]>65535 || ports[2]<1 || ports[2]>65535) exit 1
      print ip, ports[1], ports[2]
    }' <(printf '%s\n' "$topology") - <<< "$raw"); then
    classify join-meet yes "unsafe membership or endpoint on $target"
    return 1
  fi
  read -r ip port cport <<< "$endpoint"
  if [ -n "$check_empty" ]; then
    if ! size=$(command_on "$target" DBSIZE) || ! [[ "$size" =~ ^[0-9]+$ ]]; then
      classify join-view yes "cannot check database size on $target"
      return 1
    fi
    if [ "$size" != 0 ]; then
      classify join-meet no "$target contains data"
      return 1
    fi
    src=$(awk '$3=="master" && $5>0 && $6 && $2!="-" {print $2; exit}' <<< "$topology")
    if [ -z "$src" ]; then
      classify join-view yes "no healthy slot-owning primary in view of $via"
      return 1
    fi
    sync_functions "$src" "$target" || return 1
  fi
  command_ok "$via" CLUSTER MEET "$ip" "$port" "$cport" || {
    classify join-meet yes "MEET for $target failed on $via"
    return 1
  }
  deadline=$((SECONDS + ${MEET_CONFIRM_BUDGET:-5}))
  until topology=$(read_view "$via") && slotless_target "$topology" "$target" "$target_id"; do
    if (( SECONDS >= deadline )); then
      classify join-meet yes "cannot confirm $target via $via"
      return 1
    fi
    sleep 1
  done
  printf '%s\n' "$topology"
}

# RESTORE is atomic and may already have committed before a MEET retry.
sync_functions() {
  set +x
  local via=$1 target=$2 dst src reply
  dst=$(command_on "$target" -e FUNCTION LIST) || {
    classify join-view yes "cannot list functions on $target"
    return 1
  }
  [ -z "${dst%$'\r'}" ] || return 0
  src=$(command_on "$via" -e FUNCTION LIST) || {
    classify join-view yes "cannot list functions on $via"
    return 1
  }
  [ -n "${src%$'\r'}" ] || return 0

  # Keep the binary payload out of shell variables and suppress the CLI delimiter.
  reply=$(set -o pipefail; command_on "$via" -e -D "" FUNCTION DUMP |
    command_on "$target" -e -x FUNCTION RESTORE) || reply=""
  [[ "${reply%$'\r'}" == OK ]] && return 0
  classify join-meet yes "cannot copy functions from $via to $target"
  return 1
}

# An interrupted join may have completed MEET. Repair the binding in place.
attach_replica() {
  local via=$1 target=$2 master_id=$3 topology own target_id
  topology=$(read_view "$via") || { classify join-view yes "$via is unreadable"; return 1; }
  check_replica_shards "$topology" "$target" || return 1
  own=$(read_view "$target") || { classify join-view yes "$target is unreadable"; return 1; }
  target_id=$(awk '$7 {print $1}' <<< "$own") || return 1
  if awk -v host="$target" -v id="$target_id" '$2==host && $1!=id {old=1} END {exit !old}' <<< "$topology"; then
    topology=$(forget_stale_replica "$via" "$target" "$target_id" "$topology" "$own") || return 1
  fi
  if awk -v host="$target" -v id="$target_id" '$2==host || $1==id {exit 1}' <<< "$topology"; then
    topology=$(meet_isolated_node "$via" "$target" "$topology") || return 1
    check_replica_shards "$topology" "$target" || return 1
    own=$(read_view "$target") || { classify join-view yes "$target is unreadable"; return 1; }
    target_id=$(awk '$7 {print $1}' <<< "$own") || return 1
  fi
  check_replica_shards "$own" "$target" || return 1
  if replica_bound "$topology" "$target" "$master_id" "$target_id" &&
     replica_bound "$own" "$target" "$master_id" "$target_id"; then return 0; fi
  if ! slotless_target "$topology" "$target" "$target_id" ||
     ! awk -v host="$target" -v id="$target_id" -v parent="$master_id" '
       $2==host || $1==id {n++; safe=($7 && $1==id && $2==host && $5==0 && $6 && !$8)}
       $1==parent {found=($3=="master" && $5>0 && $6)}
       END {exit !(n==1 && safe && found)}' <<< "$own"; then
    classify join-repair yes "cannot prove safe replica binding of $target to $master_id"
    return 1
  fi
  command_ok "$target" CLUSTER REPLICATE "$master_id" || {
    classify join-replicate yes "REPLICATE rejected by $target"
    return 1
  }
  if ! topology=$(read_view "$via") || ! own=$(read_view "$target") ||
     ! replica_bound "$topology" "$target" "$master_id" "$target_id" ||
     ! replica_bound "$own" "$target" "$master_id" "$target_id"; then
    classify join-confirm yes "cannot confirm binding of $target on both ends"
    return 1
  fi
}

# Check again at the point of reset. A previously reset shard pod is
# already isolated and must not be assigned a new identity on each retry.
resettable_id() {
  local topology
  topology=$(read_view "$1") || return 1
  awk -v host="$1" -v mode="${2:-}" '
    mode=="shard" && ($8 || ($7 && $2!=host)) {bad=1}
    $7 && $6 && !$5 && !$8 {id=$1; role=$3}
    END {
      if (bad || !id) exit 1
      if (mode=="shard" && NR==1 && role=="master") print "isolated:" id
      else print id
    }' <<< "$topology"
}

# RESET HARD changes the local ID. On replay the surviving views can
# contain a different set of old IDs, including noaddr rows. Attribute
# each ID to an exact announced FQDN in at least one view or to a local
# pre-reset identity. Never infer ownership from failure flags alone.
shard_residue() {
  local leaving=$1 originals=$2 forgotten=$3 pod view
  shift 3
  # Run in command substitution. Do not accept a partial stream.
  set -o pipefail
  for pod in "$@"; do
    view=$(read_view "$pod" complete) || return 1
    printf '@ %s\n%s\n' "$pod" "$view"
  done | LC_ALL=C awk -v leaving="$leaving" -v originals="$originals" \
      -v survivors="$*" -v forgotten="$forgotten" '
    BEGIN {
      n=split(leaving, names, ",")
      for (i=1;i<=n;i++) departing[names[i]]=1
      n=split(survivors, names)
      for (i=1;i<=n;i++) live[names[i]]=1
      n=split(originals, pairs)
      for (i=1;i<=n;i++) {
        split(pairs[i], kv, "=")
        sub(/^isolated:/, "", kv[2])
        owner[kv[2]]=kv[1]
      }
      n=split(forgotten, names)
      for (i=1;i<=n;i++) gone[names[i]]=1
    }
    $1=="@" {via=$2; next}
    {
      if ($8 || ($1 in gone)) exit 1
      if ($7 && ($2!=via || !$6)) exit 1
      total[via]+=$5
      seen[$1]=1
      slots[$1]+=$5
      if ($2=="-") next
      if (!($2 in live) && !($2 in departing)) exit 1
      if (($1 in owner) && owner[$1]!=$2) exit 1
      owner[$1]=$2
    }
    END {
      for (host in live) if (total[host]!=16384) exit 1
      for (id in seen) {
        if (!(id in owner)) exit 1
        if (owner[id] in departing) {
          if (slots[id]) exit 1
          print id
        }
      }
    }'
}

# Sweep the union of matching ids from ALL survivors, then prove their
# absence, even on replay when the chosen vantage no longer sees the target.
# Only memberLeave may skip reset of an unreachable target, after fencing
# that path with a positive surviving-primary check.
purge_nodes() {
  local roster=$1 leaving=$2 mode=$3 shard list pod id topology out
  local removed="" leftover="" ids="" matches original remaining=() targets=() hosts=()
  IFS=, read -r -a targets <<< "$leaving"
  while read -r shard list; do
    IFS=, read -r -a hosts <<< "$list"
    for pod in "${hosts[@]}"; do
      [[ ",$leaving," == *",$pod,"* ]] && continue
      if [[ "$mode" == shard ]] && ! host_resolves "$pod"; then
        # The roster can still list a sibling already removed by a previous
        # shardRemove. Require proof from each survivor in both sweeps.
        leftover="${leftover:+$leftover,}$pod"
      else
        remaining+=("$pod")
      fi
    done
  done <<< "$roster"
  if [ "${#remaining[@]}" -eq 0 ]; then
    classify remove-roster yes 'no remaining nodes available'
    return 1
  fi

  if [[ "$mode" != unreachable ]]; then
    for pod in "${targets[@]}"; do
      id=$(resettable_id "$pod" "$mode") || {
        classify remove-reset yes "cannot prove that $pod is slotless"
        return 1
      }
      removed="$removed $pod=$id"
      if [[ "$id" != isolated:* ]]; then ids="$ids $id"; fi
    done
  fi

  if [[ "$mode" == shard ]]; then
    matches=$(shard_residue "$leaving" "$removed" "" "${remaining[@]}") || {
      classify remove-roster yes "cannot prove ownership, zero slots and closed migrations on all survivors"
      return 1
    }
    ids="$ids $matches"
  else
    for pod in "${remaining[@]}"; do
      topology=$(read_view "$pod") || { classify remove-roster yes "cannot read $pod"; return 1; }
      matches=$(awk -v leave=",$leaving," '
        index(leave, "," $2 ",") {if ($5 || $8) exit 1; print $1}
      ' <<< "$topology") || {
        classify remove-roster yes "departing slot owner visible on $pod"
        return 1
      }
      ids="$ids $matches"
    done
  fi
  ids=$(printf '%s\n' "$ids" | tr ' ' '\n' | LC_ALL=C sort -u)
  for original in $removed; do
    pod=${original%=*}
    if ! id=$(resettable_id "$pod" "$mode") || [[ "$id" != "${original#*=}" ]]; then
      classify remove-reset yes "identity or slot state changed on $pod"
      return 1
    fi
    if [[ "$id" != isolated:* ]] && ! command_ok "$pod" CLUSTER RESET HARD; then
      classify remove-reset yes "cannot safely reset $pod"
      return 1
    fi
  done

  for pod in "${remaining[@]}"; do
    for id in $ids; do
      out=$(command_on "$pod" CLUSTER FORGET "$id") || out=""
      case "$out" in
        OK|*"Unknown node"*) ;;
        *) classify remove-forget yes "failed to forget $id on $pod"; return 1 ;;
      esac
    done
  done

  if [[ "$mode" == shard ]]; then
    if ! matches=$(shard_residue "$leaving" "" "${ids//$'\n'/ }" "${remaining[@]}") ||
       [ -n "$matches" ]; then
      classify remove-confirm yes "cannot confirm absence of departing shard on all survivors"
      return 1
    fi
  else
    for pod in "${remaining[@]}"; do
      topology=$(read_view "$pod") || { classify remove-confirm yes "cannot verify $pod"; return 1; }
      if ! awk -v names=",$leaving," -v ids="${ids//$'\n'/ }" '
        BEGIN {n=split(ids, a); for (i=1;i<=n;i++) old[a[i]]=1}
        index(names, "," $2 ",") || ($1 in old) {exit 1}
      ' <<< "$topology"; then
        classify remove-confirm yes "departing node still present on $pod"
        return 1
      fi
    done
  fi
  for pod in ${leftover//,/ }; do
    if host_resolves "$pod"; then
      classify remove-confirm yes "$pod is resolvable again, retrying the sweep"
      return 1
    fi
  done
}
