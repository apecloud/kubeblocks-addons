#!/bin/bash

# Check membership from a surviving peer. An isolated target may consider
# itself a master even before it joins.
member_vantage() {
  local target=$1 peer info
  for peer in ${CURRENT_SHARD_POD_FQDN_LIST//,/ }; do
    [ "$peer" != "$target" ] || continue
    info=$(cluster_info "$peer") || continue
    if [[ "$info" == "ok 16384 "* ]]; then
      echo "$peer"
      return 0
    fi
  done
  classify member-vantage yes "no healthy in-shard peer of $target"
}

# The action target can be newer than both lists (join) or already
# removed from both (leave). Trust the injected pod only within this
# shard's headless service and never override a known foreign membership.
action_members() {
  local mode=$1 roster=$2 target=$3 current=$CURRENT_SHARD_POD_FQDN_LIST
  local first="${current%%,*}" shard list members="" pod
  while read -r shard list; do
    if [[ "$shard" == "$CURRENT_SHARD_COMPONENT_SHORT_NAME" ]]; then
      members=$list
    elif [[ ",$list," == *",$target,"* ]]; then
      classify "$mode-roster" no "$target belongs to $shard"
      return 1
    fi
  done <<< "$roster"
  if [[ -z "$members" || ( ",$members," != *",$target,"* && "${target#*.}" != "${first#*.}" ) ]]; then
    classify "$mode-roster" yes "cannot establish shard membership of $target"
    return 1
  fi
  for pod in ${current//,/ } "$target"; do
    [[ ",$members," == *",$pod,"* ]] && continue
    # purge_nodes sweeps the combined map, so every known survivor must
    # be there before issuing FAILOVER, RESET or FORGET.
    if [[ "$mode" == leave && "$pod" != "$target" ]]; then
      classify leave-roster yes "remaining member $pod missing from combined roster"
      return 1
    fi
    members="$members,$pod"
  done
  echo "$members"
}

# A stale hostname or a reused ID must not hide behind the slot owner.
promoted_joiner() {
  awk -v host="$2" -v id="$3" -v require_self="$4" '
    $2==host || $1==id {
      count++
      valid=($1==id && $2==host && $3=="master" && $5>0 && $6 && (!require_self || $7))
    }
    END {exit !(count==1 && valid)}
  ' <<< "$1"
}

member_join() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=memberJoin target="${KB_JOIN_MEMBER_POD_FQDN:-}" via topology master id name
  local current="${CURRENT_SHARD_POD_FQDN_LIST:-}" roster own target_id
  if [[ -z "$target" || -z "$current" ]]; then
    classify env-contract no 'KB_JOIN_MEMBER_POD_FQDN and current shard pods are required'
    return 1
  fi
  if [[ ",$current," != *",$target,"* ]]; then
    roster=$(parse_shard_fqdn_map) || return 1
    current=$(action_members join "$roster" "$target") || return 1
  fi
  local CURRENT_SHARD_POD_FQDN_LIST=$current
  via=$(member_vantage "$target") || return 1
  if ! topology=$(read_view "$via") || ! master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST"); then
    classify join-master yes "cannot identify a single slot owner via $via"
    return 1
  fi
  read -r id name _ <<< "$master"
  check_replica_shards "$topology" "$target" || return 1
  # A previously successful join can be replayed after a failover.
  if [ "$name" = "$target" ]; then
    if own=$(read_view "$target") &&
       promoted_joiner "$topology" "$target" "$id" 0 &&
       promoted_joiner "$own" "$target" "$id" 1; then
      return 0
    fi
    classify join-confirm yes "cannot confirm $target as primary $id"
    return 1
  fi
  attach_replica "$via" "$target" "$id" || return 1
  if ! own=$(read_view "$target") || ! target_id=$(awk '$7 {print $1}' <<< "$own") ||
     ! topology=$(read_view "$via") || ! master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST") ||
     [[ "${master%% *}" != "$id" ]] || ! replica_bound "$topology" "$target" "$id" "$target_id" ||
     ! replica_bound "$own" "$target" "$id" "$target_id"; then
    classify join-confirm yes "primary changed or $target has not joined"
    return 1
  fi
}

member_leave() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=memberLeave target="${KB_LEAVE_MEMBER_POD_FQDN:-}" roster via topology
  local current="${CURRENT_SHARD_POD_FQDN_LIST:-}" master id name candidate pong mode=reachable
  if [[ -z "$target" || -z "$current" ]]; then
    classify env-contract no 'KB_LEAVE_MEMBER_POD_FQDN and current shard pods are required'
    return 1
  fi
  roster=$(parse_shard_fqdn_map) || return 1
  current=$(action_members leave "$roster" "$target") || return 1
  local CURRENT_SHARD_POD_FQDN_LIST=$current
  via=$(member_vantage "$target") || return 1
  if ! topology=$(read_view "$via") || ! master=$(shard_master "$topology" "$current"); then
    classify leave-orphan-guard yes "no confirmed slot owner in the shard"
    return 1
  fi
  read -r id name _ <<< "$master"
  check_replica_shards "$topology" || return 1
  if ! pong=$(command_on "$target" PING); then
    mode=unreachable
  elif [[ "$pong" != PONG ]]; then
    classify leave-ping yes "cannot authenticate to $target"
    return 1
  fi
  if [[ "$name" == "$target" ]]; then
    if [[ "$mode" == unreachable ]]; then
      classify leave-orphan-guard yes "unreachable $target still owns slots"
      return 1
    fi
    candidate=$(pick_candidate "$target") || return 1
    promote_replica "$candidate" "$target" || return 1
  fi
  purge_nodes "$roster" "$target" "$mode"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # shellcheck source=/dev/null
  source /scripts/roster.sh
  # shellcheck source=/dev/null
  source /scripts/switchover.sh
  case "${1:-}" in
    --join) member_join ;;
    --leave) member_leave ;;
    *) classify argument no 'expected --join or --leave' ;;
  esac
fi
