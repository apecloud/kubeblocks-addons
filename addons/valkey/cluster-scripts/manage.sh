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
      if ! read_view "$pod" >/dev/null ||
         ! info=$(cluster_info "$pod") || [[ "$info" == *" 16384 "* ]] ||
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
      if ! read_view "${first%:*}" >/dev/null ||
         ! command_ok "${first%:*}" CLUSTER RESET HARD; then
        classify formation-reset yes "RESET failed on $first"
        return 1
      fi
    done
    while read -r shard list; do
      for pod in ${list//,/ }; do
        if ! read_view "$pod" >/dev/null ||
           ! info=$(cluster_info "$pod") || [[ "$info" != *" 0 1" ]]; then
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

# Each source gives its highest excess slots. Re-rank the remaining
# owners after every transfer, sharing one deadline across all donors.
reshard_to_master() {
  local via=$1 target=$2 deadline raw topology master own donors count id host
  local m sum q r keep delta plan moved=0
  deadline=$(migration_deadline)
  while :; do
    if ! raw=$(command_on "$via" CLUSTER NODES) || ! topology=$(parse_view "$raw" complete) ||
       ! { master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST") ||
           master=$(shard_master "$topology" "$CURRENT_SHARD_POD_FQDN_LIST" empty); } ||
       [[ "${master%% *}" != "$target" ]]; then
      classify migrate-read yes "cannot confirm $target via $via"
      return 1
    fi
    own=${master##* }
    donors=$(awk -v target="$target" '$3=="master" && $5>0 && $1!=target {print $5, $1, $2}' \
      <<< "$topology" | LC_ALL=C sort -k1,1nr -k2,2)
    m=1
    sum=$own
    while read -r count id host; do
      [ -n "$id" ] || continue
      m=$((m+1))
      sum=$((sum+count))
    done <<< "$donors"
    if (( m < 3 || sum != 16384 )); then
      classify migrate-plan yes "invalid slot coverage ($sum slots on $m masters)"
      return 1
    fi
    q=$((16384/m))
    r=$((16384%m))
    # A previously balanced shard may own the extra slot before replica join.
    if (( own == q || (!moved && r && own == q+1) )); then return 0; fi
    delta=0
    while read -r count id host; do
      keep=$q
      if (( r > 0 )); then keep=$((q+1)); r=$((r-1)); fi
      delta=$((count-keep))
      if (( delta > 0 )); then break; fi
    done <<< "$donors"
    if (( delta <= 0 || own+delta > q )); then
      classify migrate-plan yes "unbalanced donors for $target via $via"
      return 1
    fi
    if (( SECONDS >= deadline )); then
      classify progress yes "remaining=$((q-own))"
      return 1
    fi
    plan=$(node_slot_ranges "$raw" "$id" | awk -v skip="$keep" -v target="$target" '
      { n=$2-$1+1 }
      skip>=n {skip-=n; next}
      {print $1+skip, $2, target; skip=0}')
    migrate_to_plan "$via" "$topology" "$host" "$id" "$plan" "$deadline" || return 1
    moved=1
  done
}

# Prefer the current slot owner after a switchover, including during a
# partially committed replica join. Add ordinal zero only for a new shard.
drive_shard_completion() {
  local via=$1 topology master first id name pod list=$CURRENT_SHARD_POD_FQDN_LIST
  topology=$(read_view "$via") || { classify join-view yes "cannot read $via"; return 1; }
  check_replica_shards "$topology" || return 1
  if ! awk -v pods=",$list," 'index(pods, "," $2 ",") && $3=="master" {found=1}
     END {exit !found}' <<< "$topology"; then
    first=$(ordinal_zero "$list") || return 1
    read_view "$first" >/dev/null || { classify join-view yes "cannot verify $first"; return 1; }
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
  read -r id name _ <<< "$master"
  reshard_to_master "$via" "$id" || return 1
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
  drive_shard_completion "$via"
}

post_provision() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=postProvision roster via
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

# The largest survivors keep the remainder slots. Hand out the departing
# master's ascending ranges consecutively, stopping when its slots run out.
removal_plan() {
  local topology=$1 raw=$2 id=$3 own=$4 list=$5
  {
    awk -v pods=",$list," '$3=="master" && $5 && $6 && !index(pods, "," $2 ",") {print $5,$1,$2}' \
      <<< "$topology" | LC_ALL=C sort -k1,1nr -k2,2
    node_slot_ranges "$raw" "$id"
  } | awk -v own="$own" '
    NF==3 {count[++m]=$1; id[m]=$2; sum+=$1; next}
    {
      if (m<3 || sum+own!=16384) exit 1
      start=$1
      while (start<=$2) {
        while (need<=0) {
          if (++i>m) exit 1
          need=int(16384/m)+(i<=16384%m)-count[i]
        }
        last=start+need-1
        if (last>$2) last=$2
        print start,last,id[i]
        need-=last-start+1
        start=last+1
      }
    }'
}

shard_remove() {
  # Used by classify in roster.sh.
  # shellcheck disable=SC2034
  local action=shardRemove roster via topology owner id own list=$CURRENT_SHARD_POD_FQDN_LIST
  local raw host plan deadline
  deadline=$(migration_deadline)
  roster=$(load_roster) || return 1
  via=$(find_vantage "$roster" "$CURRENT_SHARD_COMPONENT_SHORT_NAME") || return 1
  raw=$(command_on "$via" CLUSTER NODES) || { classify migrate-read yes "cannot read $via"; return 1; }
  topology=$(parse_view "$raw" complete) || { classify migrate-plan yes "invalid view on $via"; return 1; }
  check_replica_shards "$topology" || return 1
  # After a reset the old master may no longer be visible. Only drain a
  # slot owner. The purge still validates all survivors on every replay.
  if awk -v pods=",$list," 'index(pods, "," $2 ",") && $3=="master" && $5 {seen=1}
    END {exit !seen}' <<< "$topology"; then
    if ! owner=$(shard_master "$topology" "$list" empty); then
      classify remove-view yes 'cannot identify the departing master'
      return 1
    fi
    read -r id host own <<< "$owner"
    if ! plan=$(removal_plan "$topology" "$raw" "$id" "$own" "$list") || [ -z "$plan" ]; then
      classify migrate-plan yes "need three healthy receivers and full slot coverage"
      return 1
    fi
    migrate_to_plan "$via" "$topology" "$host" "$id" "$plan" "$deadline" || return 1
    if ! topology=$(read_view "$via") || ! owner=$(shard_master "$topology" "$list" empty) ||
       [[ "${owner%% *}" != "$id" || "${owner##* }" != 0 ]]; then
      classify remove-confirm yes "zero slots not confirmed for $id"
      return 1
    fi
  fi
  # Even a previously removed shard can leave rows on just one survivor.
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
