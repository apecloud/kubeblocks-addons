#!/bin/bash
# An eligible candidate must replicate the current in-shard slot owner.
# Re-read on the candidate itself before issuing CLUSTER FAILOVER.
candidate_replicates_this_shard() {
  local candidate=$1 current=$2 verify="${3:-}" topology master id name
  if topology=$(read_view "$candidate"); then
    # Selection silently skips unsuitable candidates. Before promotion,
    # surface the specific reason a selected candidate is unsafe.
    if [ -n "$verify" ]; then check_replica_shards "$topology" "$candidate" || return 1; fi
    if master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST"); then
      read -r id name _ <<< "$master"
      if [[ "$name" == "$current" ]] && replica_bound "$topology" "$candidate" "$id"; then return 0; fi
    fi
  fi
  if [ -n "$verify" ]; then
    classify candidate-state yes "$candidate is not a healthy replica of $current"
  fi
  return 1
}

pick_candidate() {
  local current=$1 candidate sorted
  sorted=$(printf '%s\n' "${CURRENT_SHARD_POD_FQDN_LIST//,/$'\n'}" | LC_ALL=C sort)
  while read -r candidate; do
    [ "$candidate" != "$current" ] || continue
    if candidate_replicates_this_shard "$candidate" "$current"; then
      echo "$candidate"
      return 0
    fi
  done <<< "$sorted"
  classify candidate-pick yes "no healthy replica of $current available"
}

switchover_converged() {
  local candidate=$1 current=$2 topology master id name
  topology=$(read_view "$candidate") || return 1
  master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST") || return 1
  read -r id name _ <<< "$master"
  [[ "$name" == "$candidate" ]] && replica_bound "$topology" "$current" "$id"
}

promote_replica() {
  local candidate=$1 current=$2 deadline reply
  if switchover_converged "$candidate" "$current"; then return 0; fi
  candidate_replicates_this_shard "$candidate" "$current" verify || return 1
  # A lost reply can still mean promotion is in progress. Never resend.
  set +x
  reply=$(command_on "$candidate" CLUSTER FAILOVER) || reply=${reply:-}
  reply=${reply%$'\r'}
  if [[ -n "$reply" && "$reply" != OK ]]; then
    switchover_converged "$candidate" "$current" && return 0
    classify failover yes "FAILOVER rejected by $candidate"
    return 1
  fi
  # The command is asynchronous. Confirm both sides from one fresh view,
  # leaving time within the action timeout for transient command failures.
  deadline=$((SECONDS + ${SWITCHOVER_CONFIRM_BUDGET:-30}))
  until switchover_converged "$candidate" "$current"; do
    if (( SECONDS >= deadline )); then
      classify failover-confirm yes "slot transfer to $candidate not yet confirmed"
      return 1
    fi
    sleep 1
  done
}

# Extend only switchover's local list. A new ordinal must match both
# the Pod name stem and the entire headless Service domain.
add_switchover_host() {
  local host=$1 first=${CURRENT_SHARD_POD_FQDN_LIST%%,*}
  local pod=${host%%.*} known=${first%%.*}
  [[ -n "$first" && -n "$host" && "$host" != *[[:space:],]* ]] || return 1
  [[ ",$CURRENT_SHARD_POD_FQDN_LIST," != *",$host,"* ]] || return 0
  [[ "$first" == *.?* && "$host" == *.?* && "${host#*.}" == "${first#*.}" &&
     "$known" =~ ^.+-[0-9]+$ && "$pod" =~ ^.+-[0-9]+$ && "${pod%-*}" == "${known%-*}" ]] || return 1
  CURRENT_SHARD_POD_FQDN_LIST+=",$host"
}

switchover() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=switchover candidate="${KB_SWITCHOVER_CANDIDATE_FQDN:-}"
  local current="${KB_SWITCHOVER_CURRENT_FQDN:-}" topology host master owner
  local CURRENT_SHARD_POD_FQDN_LIST="${CURRENT_SHARD_POD_FQDN_LIST:-}"
  if ! add_switchover_host "$current"; then
    classify env-contract no 'expected current in-shard pod'
    return 1
  fi
  if [[ -n "$candidate" ]] && { [[ "$current" == "$candidate" ]] || ! add_switchover_host "$candidate"; }; then
    classify candidate no "invalid in-shard candidate $candidate"
    return 1
  fi
  topology=$(read_view "$current") || topology=""
  while read -r _ host _; do
    add_switchover_host "$host" || continue
  done <<< "$topology"
  # The controller can replay a finished switch with the old current pod,
  # whose live role label is by then empty or secondary. Confirm the observed
  # promotion first. Only a pod still labeled primary may start a new one.
  owner=$candidate
  if [ -z "$owner" ] && master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST"); then
    read -r _ owner _ <<< "$master"
  fi
  if [[ -n "$owner" && "$owner" != "$current" ]] && switchover_converged "$owner" "$current"; then return 0; fi
  if [[ "${KB_SWITCHOVER_ROLE:-}" != primary ]]; then
    classify env-contract no "$current is not labeled primary and no completed switchover is confirmed"
    return 1
  fi
  if [ -z "$candidate" ]; then candidate=$(pick_candidate "$current") || return 1; fi
  promote_replica "$candidate" "$current"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # shellcheck source=/dev/null
  source /scripts/roster.sh
  switchover
fi
