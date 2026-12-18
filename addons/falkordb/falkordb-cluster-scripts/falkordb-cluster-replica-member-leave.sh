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

# Write into the caller's variable to avoid a subshell per topology row.
node_hostname() {
  local addr
  read -r _ addr _ <<< "$1"
  if [[ $addr == *,* ]]; then
    addr=${addr#*,}
  else
    addr=""
  fi
  printf -v "$2" '%s' "${addr%%,*}"
}

node_endpoint() {
  local addr
  read -r _ addr _ <<< "$1"
  addr=${addr%%,*}
  addr=${addr%@*}
  [[ $addr =~ ^.+:[0-9]+$ ]] || return 1
  echo "$addr"
}

# Require a real CLUSTER NODES view, including exactly one local node.
myself_line() {
  local line id flags link self
  while IFS= read -r line; do
    read -r id _ flags _ _ _ _ link _ <<< "$line"
    [[ $id =~ ^[[:xdigit:]]{40}$ && ( $link == connected || $link == disconnected ) ]] || return 1
    [[ ,$flags, == *,myself,* ]] || continue
    [[ -z $self && ,$flags, =~ ,(master|slave), ]] || return 1
    self=$line
  done <<< "$1"
  [[ -n $self ]] || return 1
  echo "$self"
}

select_seed() {
  local all host pod port view self flags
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
    [[ $view == *$'\n'* ]] || continue
    self=$(myself_line "$view") || continue
    read -r seed_id _ flags _ <<< "$self"
    [[ ! ,$flags, =~ ,(fail|fail\?), ]] || continue
    seed_view=$view
    peer_hosts[$seed_id]=$host
    peer_ports[$seed_id]=$port
    peer_views[$seed_id]=$view
    return 0
  done
  # No eligible seed. Only an isolated leaving node can prove completion.
  seed_id=""
}

collect_target_ids() {
  local line hostname
  while IFS= read -r line; do
    node_hostname "$line" hostname
    if [[ ${hostname%%.*} == "$leave_name" ]]; then
      target_ids[${line%% *}]=1
    fi
  done <<< "$1"
}

# Index results by position so every probe has a separate output and status.
probe_cluster_nodes_batch() {
  local first=$1 end=$2 k pid id rc view self failed=0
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
    view=$(<"$probe_dir/$k.out") || return 1
    self=$(myself_line "$view") || return 1
    [[ ${self%% *} == "$id" ]] || return 1
    peer_hosts[$id]=${nodes[k+1]}
    peer_ports[$id]=${nodes[k+2]}
    peer_views[$id]=$view
    collect_target_ids "$view"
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
  local line id flags endpoint self rc=0
  local -a peers=()
  collect_target_ids "$seed_view"

  leave_id=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER MYID) || rc=$?
  if ((rc == 1)); then
    echo "Warning: leaving node $leave_name not reachable" >&2
    leave_id=""
  elif ((rc == 0)) && [[ $leave_id =~ ^[[:xdigit:]]{40}$ ]]; then
    target_ids[$leave_id]=1
    leave_view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) || return 1
    self=$(myself_line "$leave_view") || return 1
    [[ ${self%% *} == "$leave_id" ]] || return 1
  else
    return 1
  fi

  # The seed is already reachable via its pod FQDN. Its announced address
  # (for example an external NodePort) need not be reachable from this pod.
  while IFS= read -r line; do
    read -r id _ flags _ <<< "$line"
    [[ ! ,$flags, =~ ,(myself|handshake|noaddr), && -z ${target_ids[$id]} ]] || continue
    endpoint=$(node_endpoint "$line") || return 1
    peers+=("$id" "${endpoint%:*}" "${endpoint##*:}")
  done <<< "$seed_view"
  probe_cluster_nodes_parallel "${peers[@]}"
}

check_reachable_quorum() {
  local id flags slots total=0 reachable=0
  # An isolated node may mark every other slot owner fail? or fail. Keep
  # those owners in the denominator, unlike old masters with no slots.
  while read -r id _ flags _ _ _ _ _ slots; do
    [[ -z ${target_ids[$id]} && ,$flags, == *,master,* && -n $slots ]] || continue
    [[ ! ,$flags, =~ ,(handshake|noaddr), ]] || continue
    ((total+=1))
    if [[ -n ${peer_views[$id]} ]]; then ((reachable+=1)); fi
  done <<< "$seed_view"
  if ((total == 0 || reachable * 2 <= total)); then
    echo "Cannot reach a majority of slot owners ($reachable/$total)" >&2
    return 1
  fi
  return 0
}

guard_slot_owner() {
  local view id flags slots
  # A later view can identify a target that had no hostname in earlier views.
  for view in "$@"; do
    [[ -n $view ]] || continue
    while read -r id _ flags _ _ _ _ _ slots; do
      if [[ -n ${target_ids[$id]} && ,$flags, == *,master,* && -n $slots ]]; then
        echo "Node $id still owns slots, complete switchover first" >&2
        return 1
      fi
    done <<< "$view"
  done
}

guard_direct_master() {
  local peer id flags master found
  local -A masters=()
  # A peer may only have been identified as a leaving node by a later view.
  for peer in "${!peer_views[@]}"; do
    [[ -z ${target_ids[$peer]} ]] || continue
    while read -r id _ flags master _; do
      [[ -n ${target_ids[$id]} && ,$flags, == *,slave,* && $master != - ]] || continue
      masters[$master]=1
    done <<< "${peer_views[$peer]}"
  done

  for master in "${!masters[@]}"; do
    if [[ -z ${peer_views[$master]} || -n ${target_ids[$master]} ]]; then
      echo "Direct master $master not reachable as a survivor" >&2
      return 1
    fi
    for peer in "${!peer_views[@]}"; do
      [[ -z ${target_ids[$peer]} ]] || continue
      found=false
      while read -r id _ flags _; do
        [[ $id == "$master" ]] || continue
        if [[ ,$flags, != *,master,* || ,$flags, =~ ,(fail|fail\?|handshake|noaddr), ||
              ( $peer == "$master" && ,$flags, != *,myself,* ) ]]; then
          echo "Direct master $master unhealthy in view of $peer (flags $flags)" >&2
          return 1
        fi
        found=true
      done <<< "${peer_views[$peer]}"
      if [[ $found != true ]]; then
        echo "Direct master $master missing from view of $peer" >&2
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
  local peer view self line hostname id
  for peer in "${!peer_views[@]}"; do
    [[ -z ${target_ids[$peer]} ]] || continue
    view=$(falkordb_cluster_cli "${peer_hosts[$peer]}" "${peer_ports[$peer]}" CLUSTER NODES) || return 1
    self=$(myself_line "$view") || return 1
    [[ ${self%% *} == "$peer" ]] || return 1
    while IFS= read -r line; do
      id=${line%% *}
      node_hostname "$line" hostname
      [[ -z ${target_ids[$id]} && ${hostname%%.*} != "$leave_name" ]] || return 1
    done <<< "$view"
  done
}

reset_leaving_best_effort() {
  local view self id flags slots reply
  [[ -n $leave_id ]] || return 0
  # Recheck the local role after FORGET, before resetting the leaving node.
  if ! view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) ||
     ! self=$(myself_line "$view"); then
    echo "Warning: cannot check $leave_name before RESET SOFT" >&2
    return 0
  fi
  guard_slot_owner "$view" || return 1
  read -r id _ flags _ _ _ _ _ slots <<< "$self"
  [[ $id == "$leave_id" ]] || return 0
  if [[ ,$flags, == *,slave,* || ( ,$flags, == *,master,* && -z $slots ) ]]; then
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
  local leave_name leave_fqdn leave_port leave_id leave_view seed_id seed_view
  local -A target_ids=() peer_hosts=() peer_ports=() peer_views=()
  parse_leave_env || return 1
  select_seed || { echo "Cluster seed lookup failed" >&2; return 1; }
  if [[ -z $seed_id ]]; then
    if leave_view=$(falkordb_cluster_cli "$leave_fqdn" "$leave_port" CLUSTER NODES) &&
       [[ $leave_view != *$'\n'* ]] && myself_line "$leave_view" >/dev/null; then
      return 0
    fi
    echo "No eligible seed and cannot confirm $leave_name is isolated" >&2
    return 1
  fi

  collect_peer_views || { echo "Cannot establish cluster peer views" >&2; return 1; }
  check_reachable_quorum || return 1
  guard_slot_owner "${peer_views[@]}" "$leave_view" || return 1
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
