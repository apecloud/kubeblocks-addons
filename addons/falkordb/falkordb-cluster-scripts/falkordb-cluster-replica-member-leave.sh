#!/bin/bash

# shellcheck disable=SC2034
# shellcheck disable=SC1090
# shellcheck disable=SC2153

# This is magic for shellspec ut framework. "test" is a `test [expression]` well known as a shell command.
# Normally test without [expression] returns false. It means that __() { :; }
# function is defined if this script runs directly.
#
# shellspec overrides the test command and returns true *once*. It means that
# __() function defined internally by shellspec is called.
#
# In other words. If not in test mode, __ is just a comment. If test mode, __
# is a interception point.
# you should set ut_mode="true" when you want to run the script in shellspec file.
ut_mode="false"
test || __() { :; }

load_redis_cluster_common_utils() {
  # the common.sh and falkordb-cluster-common.sh scripts are defined in the redis cluster scripts template configmap
  # and are mounted to the same path which defined in the cmpd.spec.scripts
  kblib_common_library_file="/scripts/common.sh"
  redis_cluster_common_library_file="/scripts/falkordb-cluster-common.sh"
  source "${kblib_common_library_file}" || return 1
  source "${redis_cluster_common_library_file}"
}

parse_leave_env() {
  local var
  for var in KB_LEAVE_MEMBER_POD_NAME KB_LEAVE_MEMBER_POD_FQDN; do
    if [[ -z ${!var} ]]; then
      echo "Missing required variable $var" >&2
      return 1
    fi
  done
  leave_name=$KB_LEAVE_MEMBER_POD_NAME
  leave_fqdn=$KB_LEAVE_MEMBER_POD_FQDN
  leave_port=$(get_pod_service_port_by_network_mode "$leave_name") || return 1
}

# Parse a CLUSTER NODES view in the calling shell. Keep facts from every
# indexed view: a later peer may be the first to name a leaving ID.
parse_view_lines() {
  local -
  set -f
  local IFS=$' \t\n' LC_ALL=C
  local mode=$1 owner=$2 line id flags hostname addr self_id=""
  local -a lines f
  local -A seen=()
  if [[ $3 == --file ]]; then
    mapfile -t lines <"$4" || return 1
  else
    # IFS splitting would silently discard empty rows.
    [[ $3 != $'\n'* && $3 != *$'\n\n'* ]] || return 1
    IFS=$'\n'
    # shellcheck disable=SC2206
    lines=($3)
    IFS=$' \t\n'
  fi

  for line in "${lines[@]}"; do
    # shellcheck disable=SC2206
    f=($line)
    ((${#f[@]} >= 8)) || return 1
    id=${f[0]}
    flags=${f[2]}
    [[ ${#id} == 40 && $id != *[!0-9a-f]* &&
       ( ${f[7]} == connected || ${f[7]} == disconnected ) ]] || return 1
    [[ -z ${seen[$id]} ]] || return 1
    seen[$id]=1
    if [[ ,$flags, == *,myself,* ]]; then
      [[ -z $self_id && ( ,$flags, == *,master,* || ,$flags, == *,slave,* ) ]] || return 1
      self_id=$id
      printf -v pv_self_flags '%s' "$flags"
      printf -v pv_self_slots '%s' "${f[*]:8}"
    fi

    if [[ $mode == index || $mode == verify ]]; then
      hostname=""
      if [[ ${f[1]} == *,* ]]; then
        hostname=${f[1]#*,}
        hostname=${hostname%%,*}
      fi
      if [[ $mode == verify ]]; then
        [[ -z ${target_ids[$id]} && ${hostname%%.*} != "$leave_name" ]] || return 1
        continue
      fi
      if [[ -n $hostname ]]; then named_ids[$id]=1; fi
      if [[ ${hostname%%.*} == "$leave_name" ]]; then target_ids[$id]=1; fi
      row["$owner $id"]="$flags ${f[3]}"
      if [[ $owner == "$seed_id" ]]; then
        addr=${f[1]%%,*}
        seed_rows+=("$id" "$flags" "$((${#f[@]} > 8))" "${addr%@*}")
      fi
    fi

    if ((${#f[@]} > 8)) && [[ ,$flags, == *,master,* ]]; then
      if [[ $mode == index || $mode == slot ]]; then
        slot_owner_any[$id]=1
      elif [[ $mode == self && -n $owner && -n ${target_ids[$id]} ]]; then
        # Before RESET check all targets, but only in this fresh local view.
        printf -v reset_slot_owner '%s' "$id"
      fi
    fi
  done
  [[ -n $self_id && ( $mode != verify || $self_id == "$owner" ) ]] || return 1
  printf -v pv_self_id '%s' "$self_id"
  printf -v pv_lines '%d' "${#lines[@]}"
}

select_seed() {
  local all host pod port view
  local -a candidates
  local -A seen=()
  all=$(get_all_shards_pod_fqdns) || return 1
  IFS=, read -r -a candidates <<< "$all,$CURRENT_SHARD_POD_FQDN_LIST"
  for host in "${candidates[@]}"; do
    pod=${host%%.*}
    [[ -n $pod && $pod != "$leave_name" && -z ${seen[$pod]} ]] || continue
    seen[$pod]=1
    port=$(get_pod_service_port_by_network_mode "$pod") || return 1
    view=$(falkordb_cluster_cli "$host" "$port" CLUSTER NODES) || {
      [[ $? == 1 ]] && continue
      return 1
    }
    parse_view_lines self "" "$view" || continue
    ((pv_lines > 1)) || continue
    [[ ! ,$pv_self_flags, =~ ,(fail|fail\?), ]] || continue
    seed_id=$pv_self_id
    parse_view_lines index "$seed_id" "$view" || return 1
    peer_hosts[$seed_id]=$host
    peer_ports[$seed_id]=$port
    peer_views[$seed_id]=1
    return 0
  done
  # No eligible seed. Only an isolated leaving node can prove completion.
  seed_id=""
}

# Index results by position so every probe has a separate output and status.
probe_cluster_nodes_batch() {
  local first=$1 end=$2 k pid id rc failed=0
  local -a pids=()
  check_budget || return 3
  for ((k=first; k<end; k+=3)); do
    (
      falkordb_cluster_cli "${nodes[k+1]}" "${nodes[k+2]}" CLUSTER NODES >"$probe_dir/$k.out"
      echo $? >"$probe_dir/$k.rc"
    ) &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || failed=1
  done
  ((failed == 0)) || return 1

  # Only the parent updates the shared views and the set of leaving IDs.
  for ((k=first; k<end; k+=3)); do
    id=${nodes[k]}
    IFS= read -r rc <"$probe_dir/$k.rc" || return 1
    case "$rc" in
      0) ;;
      1) echo "Warning: peer $id not reachable" >&2; continue ;;
      3) return 3 ;;
      *) return 1 ;;
    esac
    parse_view_lines index "$id" --file "$probe_dir/$k.out" || return 1
    [[ $pv_self_id == "$id" ]] || return 1
    peer_hosts[$id]=${nodes[k+1]}
    peer_ports[$id]=${nodes[k+2]}
    peer_views[$id]=1
  done
}

probe_cluster_nodes_parallel() {
  local probe_batch=16 rc=0 start end
  local -a nodes=("$@") # Repeated ID, host, port triples.
  (($#)) || return 0
  probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/fdb-ml.XXXXXX") || return 1
  for ((start=0; start<$#; start=end)); do
    end=$((start + probe_batch * 3))
    if ((end > $#)); then end=$#; fi
    probe_cluster_nodes_batch "$start" "$end" || { rc=$?; break; }
  done
  rm -rf "$probe_dir"
  probe_dir=""
  return "$rc"
}

collect_peer_views() {
  local k id flags endpoint leave_view rc=0
  local -a peers=()

  leave_id=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER MYID) || rc=$?
  if ((rc == 1)); then
    echo "Warning: leaving node $leave_name not reachable" >&2
    leave_id=""
  elif ((rc == 0)) && [[ ${#leave_id} == 40 && $leave_id != *[!0-9a-f]* ]]; then
    target_ids[$leave_id]=1
    leave_view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) || return 1
    parse_view_lines slot "$leave_id" "$leave_view" || return 1
    [[ $pv_self_id == "$leave_id" ]] || return 1
  else
    return 1
  fi

  # The seed is already reachable via its pod FQDN. Its announced address
  # (for example an external NodePort) need not be reachable from this pod.
  for ((k=0; k<${#seed_rows[@]}; k+=4)); do
    id=${seed_rows[k]}
    flags=${seed_rows[k+1]}
    [[ ! ,$flags, =~ ,(myself|handshake|noaddr), && -z ${target_ids[$id]} ]] || continue
    endpoint=${seed_rows[k+3]}
    [[ $endpoint =~ ^.+:[0-9]+$ ]] || return 1
    peers+=("$id" "${endpoint%:*}" "${endpoint##*:}")
  done
  probe_cluster_nodes_parallel "${peers[@]}"
}

check_reachable_quorum() {
  local k id flags total=0 reachable=0
  # An isolated node may mark every other slot owner fail? or fail. Keep
  # those owners in the denominator, unlike old masters with no slots.
  for ((k=0; k<${#seed_rows[@]}; k+=4)); do
    id=${seed_rows[k]}
    flags=${seed_rows[k+1]}
    [[ -z ${target_ids[$id]} && ,$flags, == *,master,* && ${seed_rows[k+2]} == 1 ]] || continue
    [[ ! ,$flags, =~ ,(handshake|noaddr), ]] || continue
    ((total+=1))
    if [[ -n ${peer_views[$id]} ]]; then ((reachable+=1)); fi
  done
  if ((total == 0 || reachable * 2 <= total)); then
    echo "Cannot reach a majority of slot owners ($reachable/$total)" >&2
    return 1
  fi
  return 0
}

guard_slot_owner() {
  local id
  # An empty target set can mean a replay or a slot owner missing its hostname.
  if ((${#target_ids[@]} == 0)); then
    for id in "${!slot_owner_any[@]}"; do
      if [[ -z ${named_ids[$id]} ]]; then
        echo "Cannot rule out $leave_name as unnamed slot owner $id" >&2
        return 1
      fi
    done
  fi
  for id in "${!target_ids[@]}"; do
    if [[ -n ${slot_owner_any[$id]} ]]; then
      echo "Node $id still owns slots, complete switchover first" >&2
      return 1
    fi
  done
}

guard_direct_master() {
  local peer id flags master entry
  local -A masters=()
  # A peer may only have been identified as a leaving node by a later view.
  for peer in "${!peer_views[@]}"; do
    [[ -z ${target_ids[$peer]} ]] || continue
    for id in "${!target_ids[@]}"; do
      entry=${row["$peer $id"]}
      [[ -n $entry ]] || continue
      flags=${entry% *}
      master=${entry#* }
      [[ ,$flags, == *,slave,* && $master != - ]] || continue
      [[ ${#master} == 40 && $master != *[!0-9a-f]* ]] || return 1
      masters[$master]=1
    done
  done

  for master in "${!masters[@]}"; do
    if [[ -z ${peer_views[$master]} || -n ${target_ids[$master]} ]]; then
      echo "Direct master $master not reachable as a survivor" >&2
      return 1
    fi
    for peer in "${!peer_views[@]}"; do
      [[ -z ${target_ids[$peer]} ]] || continue
      entry=${row["$peer $master"]}
      if [[ -z $entry ]]; then
        echo "Direct master $master missing from view of $peer" >&2
        return 1
      fi
      flags=${entry% *}
      if [[ ,$flags, != *,master,* || ,$flags, =~ ,(fail|fail\?|handshake|noaddr), ||
            ( $peer == "$master" && ,$flags, != *,myself,* ) ]]; then
        echo "Direct master $master unhealthy in view of $peer (flags $flags)" >&2
        return 1
      fi
    done
  done
}

acl_save_leaving_best_effort() {
  local reply rc=0
  [[ -n $leave_id ]] || return 0
  reply=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" ACL SAVE) || rc=$?
  if [[ $rc != 0 || $reply != OK ]]; then
    echo "Warning: ACL SAVE failed on $leave_name" >&2
    if ((rc == 3)); then return 1; fi
  fi
}

forget_on_peers() {
  local peer target reply rc
  for peer in "${!peer_views[@]}"; do
    [[ -z ${target_ids[$peer]} ]] || continue
    for target in "${!target_ids[@]}"; do
      rc=0
      reply=$(falkordb_cluster_cli "${peer_hosts[$peer]}" "${peer_ports[$peer]}" CLUSTER FORGET "$target") || rc=$?
      if ((rc == 2)) && [[ $reply == "ERR Unknown node" || $reply == "ERR Unknown node "* ]]; then
        continue
      fi
      if [[ $rc != 0 || $reply != OK ]]; then
        echo "CLUSTER FORGET for $target failed on $peer" >&2
        return 1
      fi
    done
  done
}

verify_forgotten() {
  local peer view
  for peer in "${!peer_views[@]}"; do
    [[ -z ${target_ids[$peer]} ]] || continue
    view=$(falkordb_cluster_cli "${peer_hosts[$peer]}" "${peer_ports[$peer]}" CLUSTER NODES) || return 1
    parse_view_lines verify "$peer" "$view" || return 1
  done
}

reset_leaving_best_effort() {
  local view reply reset_slot_owner=""
  [[ -n $leave_id ]] || return 0
  # Recheck the local role after FORGET, before resetting the leaving node.
  if ! view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) ||
     ! parse_view_lines self "$leave_id" "$view"; then
    echo "Warning: cannot check $leave_name before RESET SOFT" >&2
    return 0
  fi
  if [[ -n $reset_slot_owner ]]; then
    echo "Node $reset_slot_owner still owns slots, complete switchover first" >&2
    return 1
  fi
  [[ $pv_self_id == "$leave_id" ]] || return 0
  if [[ ,$pv_self_flags, == *,slave,* || ( ,$pv_self_flags, == *,master,* && -z $pv_self_slots ) ]]; then
    if ! reply=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER RESET SOFT) || [[ $reply != OK ]]; then
      echo "Warning: RESET SOFT failed on $leave_name" >&2
    fi
  fi
}

action_budget=50

# Scope the EXIT trap to this action and its private probe directory.
cluster_member_leave() (
  local action_deadline=$(( $(budget_now) + action_budget ))
  local probe_dir=""
  trap 'rm -rf "${probe_dir:-}"' EXIT
  local leave_name leave_fqdn leave_port leave_id leave_view seed_id
  local pv_self_id pv_self_flags pv_self_slots pv_lines
  local -a seed_rows=() # Repeated ID, flags, slot presence, endpoint.
  local -A row=() slot_owner_any=() named_ids=()
  local -A target_ids=() peer_hosts=() peer_ports=() peer_views=()
  parse_leave_env || return 1
  select_seed || { echo "Cluster seed lookup failed" >&2; return 1; }
  if [[ -z $seed_id ]]; then
    if leave_view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) &&
       parse_view_lines self "" "$leave_view" && ((pv_lines == 1)); then
      return 0
    fi
    echo "No eligible seed and cannot confirm $leave_name is isolated" >&2
    return 1
  fi

  collect_peer_views || { echo "Cannot establish cluster peer views" >&2; return 1; }
  check_reachable_quorum || return 1
  guard_slot_owner || return 1
  guard_direct_master || return 1
  acl_save_leaving_best_effort || return 1
  forget_on_peers || return 1
  verify_forgotten || { echo "Could not verify removal of $leave_name" >&2; return 1; }
  reset_leaving_best_effort || return 1
  return 0
)

# Stop here when sourced by ShellSpec.
${__SOURCED__:+false} : || return 0

load_redis_cluster_common_utils || exit 1
cluster_member_leave || exit 1
exit 0
