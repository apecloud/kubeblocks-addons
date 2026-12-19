#!/bin/bash
# One postProvision invocation per shard. Every retry derives its next
# action from the engine, including retries on a different pod.

load_roster() {
  local roster shard list found=0 pod
  if [[ -z "${CURRENT_POD_NAME:-}" || -z "${CURRENT_SHARD_COMPONENT_SHORT_NAME:-}" ||
        -z "${CURRENT_SHARD_POD_FQDN_LIST:-}" || -z "${SERVICE_PORT:-}" ]]; then
    classify env-contract no 'missing pod, shard identity, pod list or service port'
    return 1
  fi
  roster=$(parse_shard_fqdn_map) || return 1
  while read -r shard list; do
    [ "$shard" = "$CURRENT_SHARD_COMPONENT_SHORT_NAME" ] || continue
    # KubeBlocks can serialize the two lists in different orders.
    [[ ",$list," == *",$CURRENT_POD_NAME."* ]] || continue
    found=1
    for pod in ${list//,/ }; do
      [[ ",$CURRENT_SHARD_POD_FQDN_LIST," == *",$pod,"* ]] || found=0
    done
    for pod in ${CURRENT_SHARD_POD_FQDN_LIST//,/ }; do
      [[ ",$list," == *",$pod,"* ]] || found=0
    done
  done <<< "$roster"
  if [ "$found" -ne 1 ]; then
    classify shard-roster yes "roster and current shard $CURRENT_SHARD_COMPONENT_SHORT_NAME disagree"
    return 1
  fi
  printf '%s\n' "$roster"
}

ordinal_zero() {
  local fqdn
  for fqdn in ${1//,/ }; do
    if [[ "${fqdn%%.*}" == *-0 ]]; then
      echo "$fqdn"
      return 0
    fi
  done
  classify shard-roster yes "ordinal zero missing from $1"
}

# Full assignment is durable across failover, even when cluster_state=fail.
# Only a complete, reachable roster with no such evidence can bootstrap.
# For removal never choose a member of the departing shard as vantage.
find_vantage() {
  local roster=$1 exclude="${2:-}" shard list pod info incomplete="" formed=""
  while read -r shard list; do
    [ "$shard" != "$exclude" ] || continue
    for pod in ${list//,/ }; do
      if ! info=$(cluster_info "$pod"); then
        incomplete=$pod
        continue
      fi
      case "$info" in
        "ok 16384 "*) echo "$pod"; return 0 ;;
        "fail 16384 "*) formed=$pod ;;
      esac
    done
  done <<< "$roster"
  if [ -n "$exclude" ] || [ -n "$formed" ] || [ -n "$incomplete" ]; then
    classify discovery yes "no healthy cluster view (formed=$formed unreadable=$incomplete)"
    return 1
  fi
  # Success with no endpoint signals the all-reachable, unformed case.
  return 0
}

form_cluster() {
  local roster=$1 shard list pod first info size partial=0
  local primaries=()
  if [ "${roster%% *}" != "$CURRENT_SHARD_COMPONENT_SHORT_NAME" ]; then
    classify formation yes "waiting for coordinator ${roster%% *}"
    return 1
  fi

  # Check every pod before the first write, including non-primary ordinals.
  while read -r shard list; do
    first=$(ordinal_zero "$list") || return 1
    primaries+=("$first:$SERVICE_PORT")
    for pod in ${list//,/ }; do
      if ! info=$(cluster_info "$pod") || [[ "$info" == *" 16384 "* ]] ||
         ! size=$(command_on "$pod" DBSIZE) || ! [[ "$size" =~ ^[0-9]+$ ]]; then
        classify formation yes "cannot confirm unformed state on $pod"
        return 1
      fi
      if [ "$size" != 0 ]; then
        classify formation no "$pod contains data, refusing to reset or create"
        return 1
      fi
      if [[ "$info" != *" 0 1" ]]; then partial=1; fi
    done
  done <<< "$roster"
  if [ "${#primaries[@]}" -lt 3 ]; then
    classify formation yes 'need at least three shards'
    return 1
  fi

  # create may stop after ADDSLOTS but before MEET. Rebuild only the
  # designated primaries of this proven empty, incomplete group.
  if [ "$partial" -eq 1 ]; then
    for first in "${primaries[@]}"; do
      command_ok "${first%:*}" CLUSTER RESET HARD || {
        classify formation-reset yes "RESET failed on $first"
        return 1
      }
    done
    while read -r shard list; do
      for pod in ${list//,/ }; do
        if ! info=$(cluster_info "$pod") || [[ "$info" != *" 0 1" ]]; then
          classify formation-reset yes "$pod not isolated and slotless after reset"
          return 1
        fi
      done
    done <<< "$roster"
  fi
  # An interrupted CLI may have committed. The caller immediately checks
  # coverage again and follows the ordinary per-shard join path.
  cluster_cli create "${primaries[@]}" --cluster-yes >/dev/null 2>&1 || true
}

# M is specific to the shard being checked. An empty joining master
# cannot lower the completion threshold for the shard ahead of it.
shard_complete_in_view() {
  awk -v pods="$2" '
    BEGIN { n=split(pods, names, ","); for (i=1;i<=n;i++) wanted[names[i]]=1 }
    $3=="master" && $5>0 {m++}
    $2 in wanted {
      if (++seen[$2]!=1 || !$6) bad=1
      if ($3=="master") {owners++; id=$1; slots=$5}
      else if ($3=="slave") parents[++replicas]=$4
      else bad=1
    }
    END {
      if (bad || owners!=1 || !slots || replicas!=n-1 || slots<int(16384/m)) exit 1
      for (i=1;i<=replicas;i++) if (parents[i]!=id) exit 1
    }
  ' <<< "$1"
}

first_incomplete_shard() {
  local topology=$1 roster=$2 shard list pod
  while read -r shard list; do
    for pod in ${list//,/ }; do
      if ! host_resolves "$pod"; then echo "$shard"; return 0; fi
    done
    if ! shard_complete_in_view "$topology" "$list"; then
      echo "$shard"
      return 0
    fi
  done <<< "$roster"
}

# The helpers below use the validated slot and diagnostic context from
# repair_open_slots. Never log raw server replies or read key names.
open_slot_count() {
  local count
  if ! count=$(command_on "$1" CLUSTER COUNTKEYSINSLOT "$k") || ! [[ "$count" =~ ^(0|[1-9][0-9]*)$ ]]; then
    classify open-read yes "$detail count unknown on $1"
    return 1
  fi
  echo "$count"
}

set_open_slot() {
  local host=$1 reply
  shift
  if reply=$(command_on "$host" CLUSTER SETSLOT "$k" "$@"); then
    reply=${reply%$'\r'}
    if [ "$reply" = OK ]; then return 0; fi
    # After T took ownership, X may have changed roles while waiting
    # for its replicas. Only this notification can tolerate those replies.
    if [[ "$host" == "$source" && "$1" == NODE ]]; then
      case "$reply" in
        NOREPLICAS|NOREPLICAS\ *|UNBLOCKED|UNBLOCKED\ *) return 0 ;;
        "ERR Please use SETSLOT only with masters."|"ERR Please use SETSLOT only with primaries.") return 0 ;;
      esac
    fi
  fi
  classify open-fix yes "$detail $1 rejected on $host"
}

require_empty_target() {
  nt=$(open_slot_count "$target") || return 1
  if [ "$nt" != 0 ]; then
    classify open-split no "$detail nx=$nx nt=$nt"
    return 1
  fi
}

# Both actions must pass this gate before resuming a migration. Never let
# the CLI elect a new owner from key counts that can change under ASK.
repair_open_slots() {
  set +x
  local via=$1 roster=$2 plan k owner x t source target migrating importing xside tside marks masters
  local pod count nx nt detail confirmed expected
  plan=$(read_markers "$via" "$roster") || return 1
  case "$plan" in
    "") return 0 ;;
    "error view "*) classify open-view yes "${plan#error view }"; return 1 ;;
    "error unknown "*) classify open-unknown no "${plan#error unknown }"; return 1 ;;
  esac
  read -r k owner x t source target migrating importing xside tside marks masters <<< "$plan"
  detail="k=$k O=$owner X=$x T=$t markers=$marks keys="
  for pod in $masters; do
    count=$(open_slot_count "$pod") || return 1
    detail="$detail$pod:$count,"
    case "$pod" in
      "$source") nx=$count ;;
      "$target") nt=$count ;;
      *) if [ "$count" != 0 ]; then classify open-unknown no "$detail"; return 1; fi ;;
    esac
  done

  expected=$owner
  if [ "$owner" = "$t" ]; then
    if [ "$nx" != 0 ]; then classify open-unknown no "$detail"; return 1; fi
    if (( xside )); then set_open_slot "$source" STABLE || return 1; fi
    if (( tside )); then set_open_slot "$target" STABLE || return 1; fi
  elif [ "$nx" = 0 ]; then
    # Fence new keys on X before trusting its empty count. Once X is
    # migrating, new keys are redirected to T. This path never moves data.
    if (( !migrating )); then set_open_slot "$source" MIGRATING "$t" || return 1; fi
    if (( !importing )); then set_open_slot "$target" IMPORTING "$x" || return 1; fi
    nx=$(open_slot_count "$source") || return 1
    if [ "$nx" != 0 ]; then
      require_empty_target || return 1
      classify open-confirm yes "$detail source count changed nx=$nx"
      return 1
    fi
    expected=$t
    set_open_slot "$target" NODE "$t" || return 1
    set_open_slot "$source" NODE "$t" || return 1
    for pod in $masters; do
      [[ "$pod" == "$source" || "$pod" == "$target" ]] && continue
      set_open_slot "$pod" NODE "$t" || return 1
    done
  elif [ "$nt" != 0 ]; then
    classify open-split no "$detail nx=$nx nt=$nt"
    return 1
  else
    # Stop new ASK redirects on X, including a replica-only marker.
    # Check for in-flight writes before and after closing each side.
    require_empty_target || return 1
    set_open_slot "$source" STABLE || return 1
    require_empty_target || return 1
    if (( tside )); then
      set_open_slot "$target" STABLE || return 1
      require_empty_target || return 1
    fi
  fi
  if ! confirmed=$(read_markers "$via" "$roster" "$k" 2>/dev/null) || [ "$confirmed" != "$k $expected" ]; then
    classify open-confirm yes "$detail not converged"
    return 1
  fi
}

# One row per donor, in deterministic order. The target may already own
# some slots on retry. Count it exactly once and never donate from it.
reshard_to_master() {
  local via=$1 topology=$2 target=$3 own=$4 donors count id delta
  local m=1 sum=$own q r keep remaining
  donors=$(awk -v target="$target" '$3=="master" && $5>0 && $1!=target {print $5, $1}' \
    <<< "$topology" | LC_ALL=C sort -k1,1nr -k2,2)
  while read -r count id; do
    [ -n "$id" ] || continue
    m=$((m+1))
    sum=$((sum+count))
  done <<< "$donors"
  if (( m < 3 || sum != 16384 )); then
    classify reshard-view yes "invalid slot coverage ($sum slots on $m masters)"
    return 1
  fi
  q=$((16384/m))
  r=$((16384%m))
  remaining=$((q-own))
  if (( remaining <= 0 )); then return 0; fi

  while read -r count id; do
    keep=$q
    if (( r > 0 )); then keep=$((q+1)); r=$((r-1)); fi
    delta=$((count-keep))
    if (( delta <= 0 )); then continue; fi
    if (( delta > remaining )); then
      classify reshard-view yes "unbalanced donors for $target via $via"
      return 1
    fi
    move_slots_bounded "$id" "$target" "$delta" || return 1
  done <<< "$donors"
  local master
  if ! topology=$(read_view "$via") || ! master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST") ||
     [[ "${master%% *}" != "$target" || "${master##* }" != "$q" ]]; then
    classify reshard-confirm yes "$target has not reached $q slots"
    return 1
  fi
}

# Prefer the current slot owner after a switchover, including during a
# partially committed replica join. Add ordinal zero only for a new shard.
drive_shard_completion() {
  local via=$1 topology master first id name own pod list=$CURRENT_SHARD_POD_FQDN_LIST
  repair_open_slots "$via" "$2" || return 1
  topology=$(read_view "$via") || { classify join-view yes "cannot read $via"; return 1; }
  check_replica_shards "$topology" || return 1
  if ! awk -v pods=",$list," 'index(pods, "," $2 ",") && $3=="master" {found=1}
     END {exit !found}' <<< "$topology"; then
    first=$(ordinal_zero "$list") || return 1
    if ! cluster_cli add-node "$first:$SERVICE_PORT" "$via:$SERVICE_PORT" >/dev/null 2>&1; then
      classify join-add-node yes "add-node for $first did not finish"
      return 1
    fi
    topology=$(read_view "$via") || { classify join-view yes "cannot verify $first"; return 1; }
  fi
  if ! master=$(shard_master "$topology" "$list") && ! master=$(shard_master "$topology" "$list" empty); then
    classify join-master yes "missing or ambiguous master of $CURRENT_SHARD_COMPONENT_SHORT_NAME"
    return 1
  fi
  read -r id name own <<< "$master"
  reshard_to_master "$via" "$topology" "$id" "$own" || return 1
  for pod in ${list//,/ }; do
    [ "$pod" != "$name" ] || continue
    attach_replica "$name" "$pod" "$id" || return 1
  done
  if ! topology=$(read_view "$via") || ! shard_complete_in_view "$topology" "$list"; then
    classify join-confirm yes "incomplete shard $CURRENT_SHARD_COMPONENT_SHORT_NAME"
    return 1
  fi
}

verify_or_join() {
  local via=$1 roster=$2 topology holder
  topology=$(read_view "$via") || { classify join-view yes "cannot read $via"; return 1; }
  # An earlier shard whose replica migrated will never release the queue.
  # Report the actual conflict even when this shard is already complete.
  check_replica_shards "$topology" || return 1
  if shard_complete_in_view "$topology" "$CURRENT_SHARD_POD_FQDN_LIST"; then return 0; fi
  holder=$(first_incomplete_shard "$topology" "$roster")
  if [ "$holder" != "$CURRENT_SHARD_COMPONENT_SHORT_NAME" ]; then
    classify join-queue yes "holder=$holder current=$CURRENT_SHARD_COMPONENT_SHORT_NAME"
    return 1
  fi
  drive_shard_completion "$via" "$roster"
}

post_provision() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=postProvision roster via deadline
  migration_deadline || return 1
  roster=$(load_roster) || return 1
  via=$(find_vantage "$roster") || return 1
  if [ -z "$via" ]; then
    form_cluster "$roster" || return 1
    via=$(find_vantage "$roster") || return 1
    if [ -z "$via" ]; then
      classify formation-confirm yes 'waiting for 16384 assigned slots'
      return 1
    fi
  fi
  verify_or_join "$via" "$roster"
}

# Assign the remainder to the largest owners, then repeatedly fill the
# largest deficit (node ID breaks ties). A retry recomputes from scratch.
drain_master() {
  local via=$1 topology=$2 id=$3 remaining=$4 plan target batch
  plan=$(awk -v leave="$id" '$3=="master" && $6 && $5 && $1!=leave {print $5,$1}' \
    <<< "$topology" | LC_ALL=C sort -k1,1nr -k2,2 | LC_ALL=C awk -v left="$remaining" '
    {count[NR]=$1; id[NR]=$2; sum+=$1}
    END {
      if (NR<3 || sum+left!=16384) exit 1
      for (i=1;i<=NR;i++) deficit[i]=int(16384/NR)+(i<=16384%NR)-count[i]
      while (left>0) {
        best=1
        for (i=2;i<=NR;i++)
          if (deficit[i]>deficit[best] || (deficit[i]==deficit[best] && id[i]<id[best])) best=i
        n=deficit[best]
        if (n<=0) exit 1
        if (n>128) n=128
        if (n>left) n=left
        print id[best], n
        deficit[best]-=n; left-=n
      }
    }') || { classify remove-drain yes "need full coverage and at least three remaining owners"; return 1; }
  while read -r target batch; do
    move_slots_bounded "$id" "$target" "$batch" || return 1
  done <<< "$plan"
}

shard_remove() {
  # shellcheck disable=SC2034
  local action=shardRemove roster via topology owner id own deadline list=$CURRENT_SHARD_POD_FQDN_LIST
  migration_deadline || return 1
  roster=$(load_roster) || return 1
  via=$(find_vantage "$roster" "$CURRENT_SHARD_COMPONENT_SHORT_NAME") || return 1
  repair_open_slots "$via" "$roster" || return 1
  topology=$(read_view "$via" complete) || { classify remove-view yes "cannot read $via"; return 1; }
  check_replica_shards "$topology" || return 1
  # A drained master may already have reset and changed ID. Only a slot
  # owner needs draining. The purge still validates every surviving view.
  if awk -v pods=",$list," 'index(pods, "," $2 ",") && $3=="master" && $5 {seen=1}
    END {exit !seen}' <<< "$topology"; then
    owner=$(shard_master "$topology" "$list" empty) || {
      classify remove-view yes 'cannot identify the departing master'; return 1
    }
    read -r id _ own <<< "$owner"
    drain_master "$via" "$topology" "$id" "$own" || return 1
    if ! topology=$(read_view "$via") || ! owner=$(shard_master "$topology" "$list" empty) ||
       [[ "${owner%% *}" != "$id" || "${owner##* }" != 0 ]]; then
      classify remove-drain yes "zero slots not confirmed for $id"
      return 1
    fi
  fi
  purge_nodes "$roster" "$list" shard
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # shellcheck source=/dev/null
  source /scripts/roster.sh
  case "${1:-}" in
    --post-provision) post_provision ;;
    --shard-remove) shard_remove ;;
    *) classify argument no 'expected --post-provision or --shard-remove' ;;
  esac
fi
