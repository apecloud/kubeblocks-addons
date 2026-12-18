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

command_on() {
  local endpoint=$1
  shift
  timeout 5 valkey-cli --raw --no-auth-warning -a "$VALKEY_DEFAULT_PASSWORD" \
    -h "$endpoint" -p "$SERVICE_PORT" "$@" 2>/dev/null
}

cluster_cli() {
  valkey-cli --no-auth-warning -a "$VALKEY_DEFAULT_PASSWORD" --cluster "$@"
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
  LC_ALL=C awk '
    function flag(name) { return index("," $3 ",", "," name ",") > 0 }
    { sub(/\r$/, "") }
    NF == 0 { next }
    NF < 8 || seen[$1]++ || $7 !~ /^[0-9]+$/ || $8 !~ /^(dis)?connected$/ { exit 1 }
    {
      split($2, addr, ",")
      host=addr[2]
      if (!host) { host=addr[1]; sub(/:[0-9]+@.*/, "", host) }
      if (!host) host="-"
      me=flag("myself")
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
        slots+=last-start+1
      }
      if (slots>16384 || (slots && role!="master")) exit 1
      print $1, host, role, $4, slots, healthy, me, open
    }
    END { if (selves != 1) exit 1 }
  ' <<< "$response"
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
  awk -v host="$2" -v parent="$3" '
    $2==host {count++; valid=($3=="slave" && $4==parent && $6)}
    END {exit !(count==1 && valid)}
  ' <<< "$1"
}

# A failed add-node may have completed MEET. Repair the binding in place
# after first proving the target is reachable, healthy and slotless.
attach_replica() {
  local via=$1 target=$2 master_id=$3 topology own
  topology=$(read_view "$via") || { classify join-view yes "$via is unreadable"; return 1; }
  if ! awk -v host="$target" '$2==host {seen=1} END{exit !seen}' <<< "$topology"; then
    cluster_cli add-node "$target:$SERVICE_PORT" "$via:$SERVICE_PORT" \
      --cluster-slave --cluster-master-id "$master_id" >/dev/null 2>&1 || true
    topology=$(read_view "$via") || { classify join-view yes "cannot verify $target"; return 1; }
  fi
  if replica_bound "$topology" "$target" "$master_id"; then return 0; fi
  own=$(read_view "$target") || { classify join-view yes "$target is unreadable"; return 1; }
  if ! awk -v host="$target" '$2==host {n++; ok=($5==0 && $6 && !$8)} END{exit !(n==1 && ok)}' <<< "$topology" ||
     ! awk -v id="$master_id" '
       $7 {safe=($5==0 && $6 && !$8)}
       $1==id {found=($3=="master" && $5>0 && $6)}
       END {exit !(safe && found)}' <<< "$own"; then
    classify join-repair yes "cannot prove safe replica binding of $target to $master_id"
    return 1
  fi
  command_ok "$target" CLUSTER REPLICATE "$master_id" || {
    classify join-replicate yes "REPLICATE rejected by $target"
    return 1
  }
  if ! topology=$(read_view "$via") || ! replica_bound "$topology" "$target" "$master_id"; then
    classify join-confirm yes "binding of $target not visible from $via"
    return 1
  fi
}

# Reset only when the latest local view still proves the node slotless.
# This also saves the identity needed to find noaddr rows after RESET HARD.
resettable_id() {
  local topology
  topology=$(read_view "$1") || return 1
  awk '$7 && $6 && !$5 && !$8 {id=$1} END{if (!id) exit 1; print id}' <<< "$topology"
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
      id=$(resettable_id "$pod") || {
        classify remove-reset yes "cannot prove that $pod is slotless"
        return 1
      }
      removed="$removed $pod=$id"
      ids="$ids $id"
    done
  fi

  for pod in "${remaining[@]}"; do
    topology=$(read_view "$pod") || { classify remove-roster yes "cannot read $pod"; return 1; }
    matches=$(awk -v leave=",$leaving," -v missing=",$leftover," '
      index(missing, "," $2 ",") {exit 1}
      index(leave, "," $2 ",") {if ($5 || $8) exit 1; print $1}
    ' <<< "$topology") || {
      classify remove-roster yes "unresolved sibling or departing slot owner visible on $pod"
      return 1
    }
    ids="$ids $matches"
  done
  ids=$(printf '%s\n' "$ids" | tr ' ' '\n' | LC_ALL=C sort -u)
  for original in $removed; do
    pod=${original%=*}
    if ! id=$(resettable_id "$pod") || [[ "$id" != "${original#*=}" ]] ||
       ! command_ok "$pod" CLUSTER RESET HARD; then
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

  for pod in "${remaining[@]}"; do
    topology=$(read_view "$pod") || { classify remove-confirm yes "cannot verify $pod"; return 1; }
    if ! awk -v names=",$leaving,$leftover," -v ids="${ids//$'\n'/ }" '
      BEGIN {n=split(ids, a); for (i=1;i<=n;i++) old[a[i]]=1}
      index(names, "," $2 ",") || ($1 in old) {exit 1}
    ' <<< "$topology"; then
      classify remove-confirm yes "departing node still present on $pod"
      return 1
    fi
  done
  for pod in ${leftover//,/ }; do
    if host_resolves "$pod"; then
      classify remove-confirm yes "$pod is resolvable again, retrying the sweep"
      return 1
    fi
  done
}
