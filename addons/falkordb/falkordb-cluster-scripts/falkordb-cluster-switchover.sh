#!/bin/bash

# This is magic for shellspec ut framework. "test" is a `test [expression]` well known as a shell command.
# Normally test without [expression] returns false. It means that __() { :; }
# function is defined if this script runs directly.
#
# shellspec overrides the test command and returns true *once*. It means that
# __() function defined internally by shellspec is called.
#
# In other words. If not in test mode, __ is just a comment. If test mode, __
# is a interception point.
#
# you should set ut_mode="true" when you want to run the script in shellspec file.
#
# shellcheck disable=SC2034
# shellcheck disable=SC2153
# shellcheck disable=SC1090
ut_mode="false"
test || __() { :; }

load_redis_cluster_common_utils() {
  # the common.sh and falkordb-cluster-common.sh scripts are defined in the falkordb-cluster-scripts-template configmap
  # and are mounted to the same path which defined in the cmpd.spec.scripts
  kblib_common_library_file="/scripts/common.sh"
  redis_cluster_common_library_file="/scripts/falkordb-cluster-common.sh"
  source "${kblib_common_library_file}" || return 1
  source "${redis_cluster_common_library_file}"
}

check_environment_exist() {
  local var
  local -a required_vars=(CURRENT_SHARD_POD_NAME_LIST CURRENT_SHARD_POD_FQDN_LIST)
  if [[ -z $KB_SWITCHOVER_CANDIDATE_FQDN ]]; then required_vars+=(CURRENT_POD_IP); fi
  for var in "${required_vars[@]}"; do
    if [[ -z ${!var} ]]; then
      echo "Missing required variable $var" >&2
      return 1
    fi
  done
}

node_role() {
  local info
  info=$(falkordb_cluster_cli "$1" "$2" INFO replication) || return $?
  case $'\n'$info$'\n' in
    *$'\nrole:master\n'*) echo primary ;;
    *$'\nrole:slave\n'*) echo secondary ;;
    *) return 1 ;;
  esac
}

current_shard_primary() {
  local info line host port
  info=$(falkordb_cluster_cli "$1" "$2" INFO replication) || return 1
  while IFS= read -r line; do
    case "$line" in
      master_host:*) host=${line#master_host:} ;;
      master_port:*) port=${line#master_port:} ;;
    esac
  done <<< "$info"
  [[ -n $host && $port =~ ^[0-9]+$ ]] || return 1
  echo "$host:$port"
}

# Keep the announced IP (possibly IPv6) and client port together.
node_endpoint() {
  local addr=${1%%,*}
  addr=${addr%@*}
  [[ $addr =~ ^.+:[0-9]+$ ]] || return 1
  echo "$addr"
}

# Never let an empty or truncated reply turn into an isolated node or omit
# a primary from the candidate checks.
read_cluster_nodes() {
  local nodes id flags link found=false
  nodes=$(falkordb_cluster_cli "$1" "$2" CLUSTER NODES) || return $?
  while read -r id _ flags _ _ _ _ link _; do
    [[ $id =~ ^[[:xdigit:]]{40}$ && ( $link == connected || $link == disconnected ) ]] || return 1
    [[ ,$flags, == *,myself,* ]] || continue
    [[ $found == false && ,$flags, =~ ,(master|slave), ]] || return 1
    found=true
  done <<< "$nodes"
  [[ $found == true ]] || return 1
  printf '%s\n' "$nodes"
}

all_shard_primaries() {
  local nodes addr flags found=false
  nodes=$(read_cluster_nodes "$1" "$2") || return 1
  while read -r _ addr flags _; do
    [[ ,$flags, == *,master,* && ! ,$flags, =~ ,(fail|fail\?), ]] || continue
    node_endpoint "$addr" || return 1
    found=true
  done <<< "$nodes"
  [[ $found == true ]]
}

node_known_by() {
  local nodes id addr hostname
  nodes=$(read_cluster_nodes "$1" "$2") || return $?
  [[ $nodes == *$'\n'* ]] || return 1
  while read -r id addr _; do
    # For replicas without a hostname the candidate is identified by node ID.
    [[ $id == "$3" ]] && return 0
    [[ $addr == *,* ]] || continue
    hostname=${addr#*,}
    hostname=${hostname%%,*}
    [[ ${hostname%%.*} == "$3" ]] && return 0
  done <<< "$nodes"
  return 1
}

check_cluster_state_ok() {
  local info
  info=$(falkordb_cluster_cli "$1" "$2" CLUSTER INFO) || return 1
  [[ $'\n'$info$'\n' == *$'\ncluster_state:ok\n'* &&
     $'\n'$info$'\n' == *$'\ncluster_slots_ok:16384\n'* ]]
}

wait_for_promotion() {
  local pod=$1 host=$2 port=$3 role attempt remaining
  local deadline=$(( $(budget_now) + 15 ))
  local cli_timeout=${cli_timeout:-3}
  for ((attempt=0; attempt<15; attempt++)); do
    remaining=$((deadline - $(budget_now)))
    ((remaining > 0)) || break
    # Bound the last INFO calls by the promotion window, including query time.
    if ((remaining < cli_timeout)); then cli_timeout=$remaining; fi
    if role=$(node_role "$host" "$port"); then
      if [[ $role == primary ]] && (( $(budget_now) <= deadline )); then return 0; fi
    elif [[ $? == 3 ]]; then
      return 1
    fi
    (( $(budget_now) < deadline )) || break
    budget_sleep 1 || return 1
  done
  echo "Candidate $pod did not become primary" >&2
  return 1
}

do_switchover() {
  local pod=$1 host=$2 port=$3 role primary primaries reply attempt
  role=$(node_role "$host" "$port") || return 1
  [[ $role != primary ]] || return 0
  [[ $role == secondary ]] || return 1

  primary=$(current_shard_primary "$host" "$port") || return 1
  if ! check_cluster_state_ok "${primary%:*}" "${primary##*:}"; then
    echo "Cluster is unhealthy or has incomplete slot coverage" >&2
    return 1
  fi
  primaries=$(all_shard_primaries "${primary%:*}" "${primary##*:}") || return 1
  while IFS= read -r primary; do
    for attempt in 1 2 3; do
      node_known_by "${primary%:*}" "${primary##*:}" "$pod" && break
      [[ $? != 3 ]] || return 1
      if ((attempt == 3)); then
        echo "Cannot confirm candidate $pod on primary $primary" >&2
        return 1
      fi
      budget_sleep 2 || return 1
    done
  done <<< "$primaries"

  check_budget "$((15 + ${cli_timeout:-3}))" || return 1
  reply=$(falkordb_cluster_cli "$host" "$port" CLUSTER FAILOVER) || return 1
  [[ $reply == OK ]] || return 1
  wait_for_promotion "$pod" "$host" "$port"
}

switchover_without_candidate() {
  local nodes id addr flags master link self_id self_flags self_slots
  local hostname pod ordinal i candidate="" candidate_host fqdn port
  local -A named=() healthy_by_pod=() healthy_by_id=()
  local -a pods retained=() ordinals=()
  nodes=$(read_cluster_nodes "$CURRENT_POD_IP" "${SERVICE_PORT:-6379}") || return 1
  while read -r self_id _ self_flags _ _ _ _ _ self_slots; do
    [[ ,$self_flags, == *,myself,* ]] && break
  done <<< "$nodes"
  # An isolated or already demoted node needs no failover, even if state is fail.
  [[ $nodes == *$'\n'* && ,$self_flags, == *,master,* && -n $self_slots ]] || return 0

  while read -r id addr flags master _ _ _ link _; do
    hostname=""
    if [[ $addr == *,* ]]; then hostname=${addr#*,}; fi
    hostname=${hostname%%,*}
    pod=${hostname%%.*}
    # A known but ineligible pod must not be reconsidered via MYID.
    [[ -n $pod ]] && named[$pod]=1
    [[ $master == "$self_id" && ,$flags, == *,slave,* && $link == connected ]] || continue
    [[ ! ,$flags, =~ ,(fail|fail\?|noaddr|handshake), ]] || continue
    if [[ -n $pod ]]; then
      healthy_by_pod[$pod]=$hostname
    elif [[ -z $hostname ]]; then
      healthy_by_id[$id]=1
    fi
  done <<< "$nodes"

  # During scale-in the topology may still contain other pods being removed.
  # Order only retained pods by numeric ordinal, then by name.
  IFS=, read -r -a pods <<< "$CURRENT_SHARD_POD_NAME_LIST"
  for pod in "${pods[@]}"; do
    [[ -n $pod && $pod != "${CURRENT_POD_NAME:-}" ]] || continue
    ordinal=2147483648
    if [[ $pod =~ -([0-9]+)$ ]]; then ordinal=$((10#${BASH_REMATCH[1]})); fi
    for ((i=${#retained[@]}; i>0; i--)); do
      ((ordinal > ordinals[i-1])) && break
      if ((ordinal == ordinals[i-1])) && [[ $pod > ${retained[i-1]} ]]; then break; fi
      retained[i]=${retained[i-1]}
      ordinals[i]=${ordinals[i-1]}
    done
    retained[i]=$pod
    ordinals[i]=$ordinal
  done

  for pod in "${retained[@]}"; do
    if [[ -n ${healthy_by_pod[$pod]:-} ]]; then
      candidate=$pod
      candidate_host=${healthy_by_pod[$pod]}
      port=$(get_pod_service_port_by_network_mode "$pod") || return 1
      break
    fi
    [[ -z ${named[$pod]:-} ]] || continue

    # Match a missing hostname by ID, which other primaries can also verify.
    fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$CURRENT_SHARD_POD_FQDN_LIST" "$pod") || continue
    port=$(get_pod_service_port_by_network_mode "$pod") || return 1
    id=$(falkordb_cluster_cli "$fqdn" "$port" CLUSTER MYID) || {
      [[ $? == 1 ]] && continue
      return 1
    }
    [[ $id =~ ^[0-9a-f]{40}$ ]] || return 1
    [[ -n ${healthy_by_id[$id]:-} ]] || continue
    candidate=$id
    candidate_host=$fqdn
    break
  done
  if [[ -z $candidate ]]; then
    echo "no eligible replica for $self_id among retained pods" >&2
    return 1
  fi
  do_switchover "$candidate" "$candidate_host" "$port"
}

switchover_with_candidate() {
  local port
  if [[ -z $KB_SWITCHOVER_CANDIDATE_NAME || -z $KB_SWITCHOVER_CANDIDATE_FQDN ]]; then
    echo "KB_SWITCHOVER_CANDIDATE_NAME or KB_SWITCHOVER_CANDIDATE_FQDN is empty" >&2
    return 1
  fi
  port=$(get_pod_service_port_by_network_mode "$KB_SWITCHOVER_CANDIDATE_NAME") || return 1
  do_switchover "$KB_SWITCHOVER_CANDIDATE_NAME" "$KB_SWITCHOVER_CANDIDATE_FQDN" "$port"
}

action_budget=50

cluster_switchover() {
  local action_deadline=$(( $(budget_now) + action_budget ))
  [[ $KB_SWITCHOVER_ROLE == primary ]] || return 0
  check_environment_exist || return 1
  if [[ -z $KB_SWITCHOVER_CANDIDATE_FQDN ]]; then
    switchover_without_candidate
  else
    switchover_with_candidate
  fi || { echo "Cluster switchover failed" >&2; return 1; }
}

# Stop here when sourced by ShellSpec.
${__SOURCED__:+false} : || return 0

load_redis_cluster_common_utils || exit 1
cluster_switchover || exit 1
exit 0
