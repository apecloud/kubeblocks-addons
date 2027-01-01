#!/bin/bash

# shellcheck disable=SC2153
# shellcheck disable=SC2207
# shellcheck disable=SC2034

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
test || __() {
 # when running in non-unit test mode, set the options "set -ex".
 set -ex;
}

retry_times=3
check_ready_times=30
retry_delay_second=2

# Timeout, in seconds, for the redis-cli cluster management commands.
#
# Some of them (add-node, cluster call, del-node, create) connect to every node of the
# cluster. If the cluster still contains a stale node that is not reachable anymore,
# redis-cli blocks on the TCP connect of that node and the command never returns. That is
# what leaves a rebuilt instance stuck as a lone "master" which is reported as primary
# while it never joined the cluster. Wrapping those commands with timeout turns the hang
# into a plain failure, so that the startup script can shut redis down and let the pod
# restart to retry, instead of hanging forever in a background process.
#
# Slot migrations (reshard / rebalance) move data, so they get a much bigger budget.
cluster_operation_timeout=${CLUSTER_OPERATION_TIMEOUT:-120}
cluster_data_operation_timeout=${CLUSTER_DATA_OPERATION_TIMEOUT:-1800}

# Some minimal images do not ship the coreutils/busybox timeout binary. Fall back to a
# no-op so that the commands below stay runnable, only without the upper bound.
if ! command -v timeout >/dev/null 2>&1; then
  timeout() {
    # drop the timeout value and run the command as is
    shift
    "$@"
  }
fi

## the component names of all shard
## the value format of ALL_SHARDS_COMPONENT_SHORT_NAMES is like "shard-98x:shard-98x,shard-cq7:shard-cq7,shard-hy7:shard-hy7"
## return the component names of all shards with the format "shard-98x,shard-cq7,shard-hy7"
get_all_shards_components() {
  local all_shards_components=""
  if is_empty "$ALL_SHARDS_COMPONENT_SHORT_NAMES"; then
    echo "Error: Required environment variable ALL_SHARDS_COMPONENT_SHORT_NAMES is not set." >&2
    return 1
  fi
  IFS=',' read -ra all_shards_component_shortname_pairs <<< "$ALL_SHARDS_COMPONENT_SHORT_NAMES"
  for pair in "${all_shards_component_shortname_pairs[@]}"; do
    IFS=':' read -r shard_name _ <<< "$pair"
    all_shards_components="${all_shards_components},${shard_name}"
  done
  all_shards_components="${all_shards_components#,}"
  echo "$all_shards_components"
  return 0
}

get_first_shard_component() {
  local components first
  components=$(get_all_shards_components) || return 1
  first=$(tr ',' '\n' <<< "$components" | LC_ALL=C sort | sed -n '/./{p;q;}')
  [[ -n "$first" ]] || return 1
  echo "$first"
}

get_all_shards_count() {
  local components shard count=0
  local -a shards
  components=$(get_all_shards_components) || return 1
  IFS=, read -ra shards <<< "$components"
  for shard in "${shards[@]}"; do
    [[ -n "$shard" ]] && ((++count))
  done
  (( count >= 3 )) || return 1
  echo "$count"
}

## the pod names of all shard, there are some environment variables name prefix with "ALL_SHARDS_POD_NAME_LIST" and
## suffix with the shard name, like "ALL_SHARDS_POD_NAME_LIST_SHARD_98X", "ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7", "ALL_SHARDS_POD_NAME_LIST_SHARD_HY7"
## - ALL_SHARDS_POD_NAME_LIST_SHARD_98X="redis-shard-98x-0,redis-shard-98x-1"
## - ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7="redis-shard-cq7-0,redis-shard-cq7-1"
## - ALL_SHARDS_POD_NAME_LIST_SHARD_HY7="redis-shard-hy7-0,redis-shard-hy7-1"
## return the pod names of all shards combined with ","
get_all_shards_pods() {
  ## list all Envs name prefix with ALL_SHARDS_POD_NAME_LIST and get them value combined with ","
  local envs
  local all_shards_pods=""
  envs=$(env | grep "^ALL_SHARDS_POD_NAME_LIST" | sort)
  while IFS='=' read -r env_name env_value; do
    if ! is_empty "$env_value"; then
      if is_empty "$all_shards_pods"; then
        all_shards_pods="$env_value"
      else
        all_shards_pods="$all_shards_pods,$env_value"
      fi
    fi
  done <<< "$envs"
  echo "$all_shards_pods"
  return 0
}

## the pod fqdn list for all shard pod, it will generate a set of variables with the shard name suffix like:
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_98X="redis-shard-98x-0.redis-shard-98x-headless.default.cluster.local,redis-shard-98x-1.redis-shard-98x-headless.default.cluster.local"
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_CQ7="redis-shard-cq7-0.redis-shard-cq7-headless.default.cluster.local,redis-shard-cq7-1.redis-shard-cq7-headless.default.cluster.local"
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_HY7="redis-shard-hy7-0.redis-shard-hy7-headless.default.cluster.local,redis-shard-hy7-1.redis-shard-hy7-headless.default.cluster.local"
## return the pod fqdn list for all shard pod combined with ","
get_all_shards_pod_fqdns() {
  ## list all Envs name prefix with ALL_SHARDS_POD_FQDN_LIST and get them value combined with ","
  local envs
  local all_shards_pod_fqdns=""
  envs=$(env | grep "^ALL_SHARDS_POD_FQDN_LIST" | sort)
  while IFS='=' read -r env_name env_value; do
    if [[ -n "$env_value" ]]; then
      if [[ -z "$all_shards_pod_fqdns" ]]; then
        all_shards_pod_fqdns="$env_value"
      else
        all_shards_pod_fqdns="$all_shards_pod_fqdns,$env_value"
      fi
    fi
  done <<< "$envs"
  echo "$all_shards_pod_fqdns"
  return 0
}

shutdown_redis_server() {
  # Not every caller passes the port (the rebuild-instance failure paths used to call this
  # without any argument), and "redis-cli -p ''" silently fails to shut the server down,
  # which leaves the pod running with a redis-server that never joined the cluster.
  local port="${1:-}"
  if is_empty "$port"; then
    port="${service_port:-6379}"
  fi
  unset_xtrace_when_ut_mode_false
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    redis-cli $REDIS_CLI_TLS_CMD -h 127.0.0.1 -p "$port" -a "$REDIS_DEFAULT_PASSWORD" shutdown
  else
    redis-cli $REDIS_CLI_TLS_CMD -h 127.0.0.1 -p "$port" shutdown
  fi
  set_xtrace_when_ut_mode_false
  echo "shutdown redis server succeeded!"
}

check_redis_server_ready() {
  unset_xtrace_when_ut_mode_false
  local host="$1"
  local port="$2"
  local max_retry=10
  local retry_interval=5
  check_ready_cmd="redis-cli $REDIS_CLI_TLS_CMD -h $host -p $port ping"
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    check_ready_cmd="redis-cli $REDIS_CLI_TLS_CMD -h $host -p $port -a $REDIS_DEFAULT_PASSWORD ping"
  fi
  logging_check_ready_cmd=${check_ready_cmd/$REDIS_DEFAULT_PASSWORD/********}
  output=$($check_ready_cmd)
  status=$?
  set_xtrace_when_ut_mode_false
  if [ $status -ne 0 ] || [ "$output" != "PONG" ] ; then
    echo "Failed to execute the check ready command: $logging_check_ready_cmd" >&2
    return 1
  fi
}

parse_advertised_svc_and_port() {
  local pod_name="$1"
  local advertised_ports="$2"
  local svc_and_port="$3"
  local pod_name_ordinal
  local found=false

  pod_name_ordinal=$(extract_obj_ordinal "$pod_name")
  IFS=',' read -ra ports_array <<< "$advertised_ports"
  for entry in "${ports_array[@]}"; do
    IFS=':' read -ra parts <<< "$entry"
    local svc_name="${parts[0]}"
    local port="${parts[1]}"
    local svc_name_ordinal

    svc_name_ordinal=$(extract_obj_ordinal "$svc_name")
    if [[ "$svc_name_ordinal" == "$pod_name_ordinal" ]]; then
      if [[ "${svc_and_port}" == "true" ]]; then
         echo "$svc_name:$port"
      else
         echo "$port"
      fi
      found=true
      return 0
    fi
  done

  if [[ "$found" == false ]]; then
    return 1
  fi
}

get_pod_service_port_by_network_mode() {
  local target_pod_name="$1"
  local service_port=${SERVICE_PORT:-6379}
  # if redis cluster is using host network, the service port should be the host network port
  if ! is_empty "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT"; then
    IFS=',' read -ra port_mappings <<< "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT"
    for mapping in "${port_mappings[@]}"; do
      shard_name=$(echo "$mapping" | cut -d':' -f1)
      mapping_port=$(echo "$mapping" | cut -d':' -f2)
      if echo "${target_pod_name}" | grep -q "$shard_name"; then
        service_port=$mapping_port
        break
      fi
    done
  fi
  echo "$service_port"
}

send_cluster_meet() {
  local primary_endpoint="$1"
  local primary_port="$2"
  local announce_ip="$3"
  local announce_port="$4"
  local announce_bus_port="$5"

  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    meet_command="redis-cli $REDIS_CLI_TLS_CMD -h $primary_endpoint -p $primary_port cluster meet $announce_ip $announce_port $announce_bus_port"
    logging_mask_meet_command="$meet_command"
  else
    meet_command="redis-cli $REDIS_CLI_TLS_CMD -h $primary_endpoint -p $primary_port -a $REDIS_DEFAULT_PASSWORD cluster meet $announce_ip $announce_port $announce_bus_port"
    logging_mask_meet_command="${meet_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "check and correct other primary nodes meet command: $logging_mask_meet_command"
  if ! $meet_command
  then
      echo "Failed to meet the node $announce_ip:$announce_port in check_and_meet_other_primary_nodes" >&2
      return 1
  else
    echo "Meet the node $announce_ip:$announce_port successfully with new announce ip $announce_ip..." >&2
    return 0
  fi
  set_xtrace_when_ut_mode_false
}

get_cluster_info() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  unset_xtrace_when_ut_mode_false
  local command="redis-cli $REDIS_CLI_TLS_CMD -h $cluster_node -p $cluster_node_port cluster info"
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    command="redis-cli $REDIS_CLI_TLS_CMD -h $cluster_node -p $cluster_node_port -a $REDIS_DEFAULT_PASSWORD cluster info"
  fi
  cluster_info=$($command)
  status=$?
  set_xtrace_when_ut_mode_false
  if [ $status -ne 0 ]; then
    echo "Failed to execute the get cluster info command" >&2
    return 1
  fi
  echo "$cluster_info"
  return 0
}

get_cluster_nodes_info() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  unset_xtrace_when_ut_mode_false
  local command="redis-cli $REDIS_CLI_TLS_CMD -h $cluster_node -p $cluster_node_port cluster nodes"
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    command="redis-cli $REDIS_CLI_TLS_CMD -h $cluster_node -p $cluster_node_port -a $REDIS_DEFAULT_PASSWORD cluster nodes"
  fi
  cluster_nodes_info=$($command)
  status=$?
  set_xtrace_when_ut_mode_false
  if [ $status -ne 0 ]; then
    echo "Failed to execute the get cluster nodes info command" >&2
    return 1
  fi
  echo "$cluster_nodes_info"
  return 0
}

# Match node IDs from `cluster nodes` output by exact field equality against:
#   $1 (node ID), host:port (addr before @), host (IP/LB host before last :),
#   or optional comma-separated hostname (Redis 7+).
# Avoids awk POSIX character classes for mawk 1.3.3 compatibility (e.g. Redis 5.0.12).
match_cluster_node_ids() {
  local cluster_nodes_info="$1"
  local target="$2"
  [ -n "$target" ] || return 0
  printf '%s\n' "$cluster_nodes_info" | awk -v target="$target" '
    {
      split($2, parts, ",")
      addr = parts[1]
      sub(/@.*$/, "", addr)
      host = addr
      sub(/:[^:]*$/, "", host)
      if ($1 == target || addr == target || host == target || parts[2] == target) print $1
    }
  '
}

get_cluster_id() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local pod_fqdn="$3"
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in get_cluster_id" >&2
    return 1
  fi
  if [ -n "${pod_fqdn}" ]; then
    # A pod that was rebuilt more than once can have several stale node ids left in the
    # cluster, all of them sharing the same announce address. Only the first one is
    # returned here, otherwise every caller that does not expect multiple lines (for
    # example "cluster forget ${node_id}") receives a broken multi-line argument.
    # Use get_cluster_ids to get all of them.
    cluster_id=$(match_cluster_node_ids "$cluster_nodes_info" "${pod_fqdn}" | head -n 1)
  else
    cluster_id=$(echo "$cluster_nodes_info" | grep "myself" | awk '{print $1}' | head -n 1)
  fi
  echo "$cluster_id"
  return 0
}

# usage: get_cluster_ids <cluster_node> <cluster_node_port> <pod_fqdn>
# Returns every node id that matches the given pod fqdn, one per line and de-duplicated.
# It is used by the rebuild-instance flow: the rebuilt pod has to forget all of its
# previous identities before it can join the cluster again.
get_cluster_ids() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local pod_fqdn="$3"
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in get_cluster_ids" >&2
    return 1
  fi
  if [ -n "${pod_fqdn}" ]; then
    match_cluster_node_ids "$cluster_nodes_info" "${pod_fqdn}" | sort -u
  else
    echo "$cluster_nodes_info" | grep "myself" | awk '{print $1}' | sort -u
  fi
  return 0
}

get_cluster_announce_ip() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in get_cluster_announce_ip" >&2
    return 1
  fi
  cluster_announce_ip=$(echo "$cluster_nodes_info" | grep "myself" | awk '{print $2}' | awk -F ':' '{print $1}')
  echo "$cluster_announce_ip"
  return 0
}

check_node_in_cluster() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local node_name="$3"
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in check_node_in_cluster" >&2
    return 1
  fi
  # if the cluster_nodes_info contains multiple lines and the node_name is in the cluster_nodes_info, return true
  if [ "$(echo "$cluster_nodes_info" | wc -l)" -gt 1 ] && [ -n "$(match_cluster_node_ids "$cluster_nodes_info" "$node_name")" ]; then
    return 0
  else
    return 1
  fi
}

send_cluster_meet_with_retry() {
  local primary_endpoint="$1"
  local primary_port="$2"
  local announce_ip="$3"
  local announce_port="$4"
  local announce_bus_port="$5"
  send_cluster_meet_result=$(call_func_with_retry $retry_times 10 send_cluster_meet "$primary_endpoint" "$primary_port" "$announce_ip" "$announce_port" "$announce_bus_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to meet the node $announce_ip:$announce_port in check_and_meet_other_primary_nodes after retry" >&2
    return 1
  fi
  return 0
}

get_cluster_info_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  # call the get_cluster_info function with call_func_with_retry function and get the output
  cluster_info=$(call_func_with_retry $retry_times $retry_delay_second get_cluster_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get the cluster info of the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  echo "$cluster_info"
  return 0
}

get_cluster_nodes_info_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  # call the get_cluster_nodes_info function with call_func_with_retry function and get the output
  cluster_nodes_info=$(call_func_with_retry $retry_times $retry_delay_second get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get the cluster nodes info of the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  echo "$cluster_nodes_info"
  return 0
}

get_cluster_id_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local pod_fqdn="$3"
  # call the execute_get_cluster_id_command function with call_func_with_retry function and get the output
  cluster_id=$(call_func_with_retry $retry_times $retry_delay_second get_cluster_id "$cluster_node" "$cluster_node_port" "${pod_fqdn}")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get the cluster id of the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  echo "$cluster_id"
  return 0
}

get_cluster_ids_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local pod_fqdn="$3"
  cluster_ids=$(call_func_with_retry $retry_times $retry_delay_second get_cluster_ids "$cluster_node" "$cluster_node_port" "${pod_fqdn}")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get the cluster ids of the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  echo "$cluster_ids"
  return 0
}

get_cluster_announce_ip_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  # call the execute_get_cluster_announce_ip_command function with call_func_with_retry function and get the output
  cluster_announce_ip=$(call_func_with_retry $retry_times $retry_delay_second get_cluster_announce_ip "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get the cluster announce ip of the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  echo "$cluster_announce_ip"
  return 0
}

check_node_in_cluster_with_retry() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local node_name="$3"
  # call the execute_check_node_in_cluster_command function with call_func_with_retry function and get the output
  check_result=$(call_func_with_retry $retry_times $retry_delay_second check_node_in_cluster "$cluster_node" "$cluster_node_port" "$node_name")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to check the node $node_name in the cluster node $cluster_node:$cluster_node_port after retry" >&2
    return 1
  fi
  return 0
}

check_redis_server_ready_with_retry() {
  local host="$1"
  local port="$2"
  # call the execute_check_redis_server_ready_command function with call_func_with_retry function and get the output
  check_result=$(call_func_with_retry $check_ready_times $retry_delay_second check_redis_server_ready "$host" "$port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to check the redis server ready after retry" >&2
    return 1
  fi
  return 0
}

# check redis cluster all slots are covered
check_slots_covered() {
  # cluster_node_endpoint_wth_port is the target node endpoint with port, for example 172.0.0.1:6379
  local node_endpoint_wth_port="$1"
  local cluster_service_port="$2"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    check=$(redis-cli $REDIS_CLI_TLS_CMD --cluster check "$node_endpoint_wth_port" -p "$cluster_service_port")
  else
    check=$(redis-cli $REDIS_CLI_TLS_CMD --cluster check "$node_endpoint_wth_port" -p "$cluster_service_port" -a "$REDIS_DEFAULT_PASSWORD")
  fi
  set_xtrace_when_ut_mode_false
  if contains "$check" "All 16384 slots covered"; then
    if contains "$check" "[ERR]" || \
       contains "$check" "[WARNING] The following slots are open" || \
       contains "$check" "has slots in importing state" || \
       contains "$check" "has slots in migrating state"; then
      echo "Redis Cluster slots are covered but cluster check is not stable:" >&2
      echo "$check" >&2
      return 1
    fi
    return 0
  fi
  echo "Redis Cluster slots are not fully covered:" >&2
  echo "$check" >&2
  return 1
}

fix_cluster_slots() {
  local node_endpoint_with_port="$1"
  local cluster_service_port="$2"
  local fix_yes_input
  local fix_yes_count
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    fix_command="redis-cli $REDIS_CLI_TLS_CMD --cluster fix $node_endpoint_with_port -p $cluster_service_port --cluster-yes"
    logging_mask_fix_command="$fix_command"
  else
    fix_command="redis-cli $REDIS_CLI_TLS_CMD --cluster fix $node_endpoint_with_port -p $cluster_service_port --cluster-yes -a $REDIS_DEFAULT_PASSWORD"
    logging_mask_fix_command="${fix_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  fix_yes_input=""
  fix_yes_count=0
  while [ "$fix_yes_count" -lt 128 ]; do
    fix_yes_input="${fix_yes_input}yes\n"
    fix_yes_count=$((fix_yes_count + 1))
  done
  echo "fix Redis Cluster slots command: printf yes... | $logging_mask_fix_command" >&2
  if ! printf "%b" "$fix_yes_input" | $fix_command; then
    set_xtrace_when_ut_mode_false
    echo "Failed to fix Redis Cluster slots for $node_endpoint_with_port" >&2
    return 1
  fi
  set_xtrace_when_ut_mode_false
  return 0
}

count_node_slots() {
  local cluster_node="$1"
  local cluster_node_port="$2"
  local node_cluster_id="$3"
  local cluster_nodes_info
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in count_node_slots" >&2
    return 1
  fi

  echo "$cluster_nodes_info" | awk -v node_id="$node_cluster_id" '
    $1 == node_id {
      count = 0
      for (i = 9; i <= NF; i++) {
        if ($i ~ /^[0-9]+$/) {
          count += 1
        } else if ($i ~ /^[0-9]+-[0-9]+$/) {
          split($i, range, "-")
          count += range[2] - range[1] + 1
        }
      }
      print count
      found = 1
    }
    END {
      if (!found) {
        exit 1
      }
    }'
}

# 0: a formed cluster exists, 1: every pod is fresh, 2: unsafe to create.
check_cluster_initialized() {
  local pod port info key value state known assigned size
  local -a pods
  local result=1
  IFS=, read -ra pods <<< "$1"
  (( ${#pods[@]} > 0 )) || return 2

  for pod in "${pods[@]}"; do
    if [[ -z "$pod" ]] || ! port=$(get_pod_service_port_by_network_mode "${pod%%.*}") ||
       ! info=$(get_cluster_info_with_retry "$pod" "$port"); then
      echo "Cannot probe Redis Cluster pod $pod" >&2
      result=2
      continue
    fi
    state="" known="" assigned="" size=""
    while IFS=: read -r key value; do
      case "$key" in
        cluster_state) state=$value ;;
        cluster_known_nodes) known=$value ;;
        cluster_slots_assigned) assigned=$value ;;
        cluster_size) size=$value ;;
      esac
    done <<< "${info//$'\r'/}"

    if [[ "$state" =~ ^(ok|fail)$ && "$known" =~ ^[0-9]+$ &&
          "$assigned" =~ ^[0-9]+$ && "$size" =~ ^[0-9]+$ ]]; then
      if [[ "$state" == ok && "$assigned" == 16384 ]] && (( 10#$size >= 3 )); then
        echo "Redis Cluster already initialized on $pod"
        return 0
      fi
      [[ "$known" == 1 && "$assigned" == 0 ]] && continue
    fi
    echo "Uncertain Redis Cluster state on $pod" >&2
    result=2
  done
  return "$result"
}

# Print the ID of a slot owner. An isolated or zero-slot node is a successful
# empty result, so a failed probe can never be mistaken for a new shard.
get_joined_primary_id() (
  unset_xtrace_when_ut_mode_false
  local host="$1" port="$2" info key value known="" node_id slots
  [[ "$port" =~ ^[0-9]+$ ]] || return 1
  info=$(get_cluster_info_with_retry "$host" "$port") || return 1
  while IFS=: read -r key value; do
    if [[ "$key" == cluster_known_nodes ]]; then
      known=$value
    fi
  done <<< "${info//$'\r'/}"
  [[ "$known" =~ ^[0-9]+$ ]] || return 1
  (( 10#$known > 1 )) || return 0

  node_id=$(get_cluster_id "$host" "$port") || return 1
  if [[ -z "$node_id" ]]; then
    echo "Failed to get the cluster id from cluster nodes of the mapping primary node: $host:$port" >&2
    return 1
  fi
  slots=$(count_node_slots "$host" "$port" "$node_id") || return 1
  [[ "$slots" =~ ^[0-9]+$ ]] || return 1
  if (( 10#$slots > 0 )); then
    echo "$node_id"
  fi
  return 0
)

# Call with xtrace disabled. Keep the password out of the argument list.
redis_cluster_cli() {
  local -a options
  read -ra options <<< "$REDIS_CLI_TLS_CMD"
  if [[ -n "$REDIS_DEFAULT_PASSWORD" ]]; then
    local -x REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
  fi
  redis-cli "${options[@]}" "$@"
}

check_initialize_nodes_empty() (
  unset_xtrace_when_ut_mode_false
  local node reply
  for node in "$@"; do
    if ! reply=$(redis_cluster_cli -h "${node%:*}" -p "${node##*:}" DBSIZE) ||
       [[ "${reply//$'\r'/}" != 0 ]]; then
      echo "Cannot confirm an empty database on $node" >&2
      return 1
    fi
  done
)

# Accept only the expected replica or a master without slots or migrations.
initial_secondary_role() {
  local nodes="$1" node_id="$2" primary_id="$3" self="${4:-}"
  [[ -n "$node_id" && "$node_id" != *$'\n'* ]] || return 1
  awk -v id="$node_id" -v primary="$primary_id" -v self="$self" '
    $1 == id && NF >= 8 {
      flags = "," $3 ","
      if (flags ~ /,(fail[?]?|handshake|noaddr),/ || (self && flags !~ /,myself,/)) next
      if (flags ~ /,slave,/ && $4 == primary) role = "slave"
      if (flags ~ /,master,/ && $4 == "-" && NF == 8) role = "master"
    }
    END { if (!role) exit 1; print role }
  ' <<< "${nodes//$'\r'/}"
}

# add-node may be interrupted after MEET but before REPLICATE. Check the same
# node ID locally before changing its role, as the primary view may be stale.
resume_initial_secondary() (
  unset_xtrace_when_ut_mode_false
  local nodes="$1" target="$2" endpoint="$3" primary_id="$4" node_id role reply
  if ! node_id=$(match_cluster_node_ids "$nodes" "$target") ||
     ! role=$(initial_secondary_role "$nodes" "$node_id" "$primary_id"); then
    echo "Cannot confirm a unique eligible secondary $target for primary $primary_id" >&2
    return 1
  fi
  [[ "$role" == slave ]] && return 0

  if ! nodes=$(get_cluster_nodes_info "${endpoint%:*}" "${endpoint##*:}") ||
     ! role=$(initial_secondary_role "$nodes" "$node_id" "$primary_id" myself); then
    echo "Cannot confirm the local role of secondary $node_id on $endpoint" >&2
    return 1
  fi
  [[ "$role" == slave ]] && return 0

  check_initialize_nodes_empty "$endpoint" || return 1
  if ! reply=$(redis_cluster_cli -h "${endpoint%:*}" -p "${endpoint##*:}" CLUSTER REPLICATE "$primary_id") ||
     [[ "${reply//$'\r'/}" != OK ]]; then
    echo "Failed to replicate secondary $endpoint to primary $primary_id" >&2
    return 1
  fi
  sleep_when_ut_mode_false 5
)

# Read the expected target/primary pairs, a blank line, then one primary view.
check_initial_secondary_replication() {
  local nodes
  nodes=$(get_cluster_nodes_info "$1" "$2") || return 1
  awk '
    function check(target) {
      if (target == "" || !(target in expected) || seen[target] == NR) return
      seen[target] = NR
      if (target in matched || $1 in claimed || NF < 8 || ($4 "") != (expected[target] "") ||
          flags !~ /,slave,/ || flags ~ /,(fail[?]?|handshake|noaddr),/) bad = 1
      matched[target] = $1
      claimed[$1] = 1
    }
    { sub(/\r$/, "") }
    !NF { view = 1; next }
    !view {
      if (NF != 2 || $1 in expected) bad = 1
      expected[$1] = $2
      pairs++
      next
    }
    {
      count[$1]++
      flags = "," $3 ","
      split($2, parts, ",")
      addr = parts[1]
      sub(/@.*$/, "", addr)
      host = addr
      sub(/:[^:]*$/, "", host)
      check($1)
      check(addr)
      check(host)
      check(parts[2])
    }
    END {
      for (target in expected)
        if (!(target in matched) || count[matched[target]] != 1) bad = 1
      if (bad || !pairs) exit 1
    }
  ' <<< "$3"$'\n\n'"$nodes"
}

verify_secondaries_in_all_primaries() {
  local expected="$1" primary_node retry_count
  shift
  (( $# > 0 )) || return 1
  for primary_node in "$@"; do
    retry_count=0
    until check_initial_secondary_replication "${primary_node%:*}" "${primary_node##*:}" "$expected"; do
      if (( retry_count >= 30 )); then
        echo "Failed to verify secondary nodes on primary $primary_node after retry" >&2
        return 1
      fi
      sleep_when_ut_mode_false 3
      ((++retry_count))
    done
  done
}

build_redis_cluster_create_command() {
  local primary_nodes="$1"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    initialize_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes --cluster-yes"
    logging_mask_initialize_command="$initialize_command"
  else
    initialize_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes -a $REDIS_DEFAULT_PASSWORD --cluster-yes"
    logging_mask_initialize_command="${initialize_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "initialize cluster command: $logging_mask_initialize_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$initialize_command"
}

build_secondary_replicated_command() {
  local secondary_endpoint_with_port="$1"
  local mapping_primary_endpoint_with_port="$2"
  local mapping_primary_cluster_id="$3"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    replicated_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster add-node $secondary_endpoint_with_port $mapping_primary_endpoint_with_port --cluster-slave --cluster-master-id $mapping_primary_cluster_id"
    logging_mask_replicated_command="$replicated_command"
  else
    replicated_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster add-node $secondary_endpoint_with_port $mapping_primary_endpoint_with_port --cluster-slave --cluster-master-id $mapping_primary_cluster_id -a $REDIS_DEFAULT_PASSWORD"
    logging_mask_replicated_command="${replicated_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "initialize cluster secondary add-node command: $logging_mask_replicated_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$replicated_command"
}

build_scale_out_shard_primary_join_command() {
  local scale_out_shard_default_primary_endpoint_with_port="$1"
  local exist_available_node="$2"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    add_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster add-node $scale_out_shard_default_primary_endpoint_with_port $exist_available_node"
    logging_mask_add_node_command="$add_node_command"
  else
    add_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster add-node $scale_out_shard_default_primary_endpoint_with_port $exist_available_node -a $REDIS_DEFAULT_PASSWORD"
    logging_mask_add_node_command="${add_node_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "scale out shard primary add-node command: $logging_mask_add_node_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$add_node_command"
}

build_reshard_command() {
  local primary_node_with_port="$1"
  local mapping_primary_cluster_id="$2"
  local slots_per_shard="$3"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    reshard_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster reshard $primary_node_with_port --cluster-from all --cluster-to $mapping_primary_cluster_id --cluster-slots $slots_per_shard --cluster-yes"
    logging_mask_reshard_command="$reshard_command"
  else
    reshard_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster reshard $primary_node_with_port --cluster-from all --cluster-to $mapping_primary_cluster_id --cluster-slots $slots_per_shard -a $REDIS_DEFAULT_PASSWORD --cluster-yes"
    logging_mask_reshard_command="${reshard_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "scale out shard reshard command: $logging_mask_reshard_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$reshard_command"
}

build_rebalance_to_zero_command() {
  local node_with_port="$1"
  local node_cluster_id="$2"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    rebalance_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster rebalance $node_with_port --cluster-weight $node_cluster_id=0 --cluster-yes "
    logging_mask_rebalance_command="$rebalance_command"
  else
    rebalance_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster rebalance $node_with_port --cluster-weight $node_cluster_id=0 --cluster-yes -a $REDIS_DEFAULT_PASSWORD"
    logging_mask_rebalance_command="${rebalance_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "set current component slot to 0 by rebalance command: $logging_mask_rebalance_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$rebalance_command"
}

build_del_node_command() {
  local available_node="$1"
  local node_to_del_cluster_id="$2"
  local do_forget_node="$3"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    del_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster del-node $available_node $node_to_del_cluster_id -p $SERVICE_PORT"
    if [[ "$do_forget_node" == "true" ]]; then
      del_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD -p $SERVICE_PORT --cluster call $available_node cluster forget $node_to_del_cluster_id"
    fi
    logging_mask_del_node_command="$del_node_command"
  else
    del_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster del-node $available_node $node_to_del_cluster_id -p $SERVICE_PORT -a $REDIS_DEFAULT_PASSWORD"
    if [[ "$do_forget_node" == "true" ]]; then
      del_node_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD -p $SERVICE_PORT --cluster call $available_node cluster forget $node_to_del_cluster_id -a $REDIS_DEFAULT_PASSWORD"
    fi
    logging_mask_del_node_command="${del_node_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "del node command: $logging_mask_del_node_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$del_node_command"
}

build_acl_save_command() {
  local service_port="$1"
  unset_xtrace_when_ut_mode_false
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    acl_save_command="redis-cli $REDIS_CLI_TLS_CMD -h localhost -p $service_port -a $REDIS_DEFAULT_PASSWORD acl save"
    logging_mask_acl_save_command="${acl_save_command/$REDIS_DEFAULT_PASSWORD/********}"
  else
    acl_save_command="redis-cli $REDIS_CLI_TLS_CMD -h localhost -p $service_port acl save"
    logging_mask_acl_save_command="$acl_save_command"
  fi
  echo "acl save command: $logging_mask_acl_save_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$acl_save_command"
}

create_redis_cluster() {
  local primary_nodes="$1"
  initialize_command=$(build_redis_cluster_create_command "$primary_nodes")
  if ! $initialize_command; then
    echo "Failed to create Redis Cluster" >&2
    return 1
  fi
  return 0
}

secondary_replicated_to_primary() {
  local secondary_endpoint_with_port="$1"
  local mapping_primary_endpoint_with_port="$2"
  local mapping_primary_cluster_id="$3"
  replicated_command=$(build_secondary_replicated_command "$secondary_endpoint_with_port" "$mapping_primary_endpoint_with_port" "$mapping_primary_cluster_id")
  replicated_output=$($replicated_command 2>&1)
  replicated_exit_code=$?
  if [ $replicated_exit_code -ne 0 ]; then
    if [ $replicated_exit_code -eq 124 ]; then
      echo "Timed out after ${cluster_operation_timeout}s while adding the secondary node $secondary_endpoint_with_port to the cluster, the cluster likely still contains an unreachable failed node (${replicated_output})" >&2
    else
      echo "Failed to replicate the secondary node $secondary_endpoint_with_port to the primary node $mapping_primary_endpoint_with_port (${replicated_output})" >&2
    fi
    return 1
  fi
  echo "$replicated_output"
  return 0
}

scale_out_shard_primary_join_cluster() {
  local scale_out_shard_default_primary_endpoint_with_port="$1"
  local exist_available_node="$2"
  add_node_command=$(build_scale_out_shard_primary_join_command "$scale_out_shard_default_primary_endpoint_with_port" "$exist_available_node")
  if ! $add_node_command; then
    echo "Failed to add the node $scale_out_shard_default_primary_endpoint_with_port to the cluster when scale_out_shard_primary_join_cluster" >&2
    return 1
  fi
  return 0
}

scale_out_shard_reshard() {
  local primary_node_with_port="$1"
  local mapping_primary_cluster_id="$2"
  local slots_per_shard="$3"
  reshard_command=$(build_reshard_command "$primary_node_with_port" "$mapping_primary_cluster_id" "$slots_per_shard")
  if ! $reshard_command; then
    echo "Failed to reshard the cluster when scale_out_shard_reshard" >&2
    return 1
  fi
  return 0
}

scale_in_shard_rebalance_to_zero() {
  local node_with_port="$1"
  local node_cluster_id="$2"
  rebalance_command=$(build_rebalance_to_zero_command "$node_with_port" "$node_cluster_id")
  if ! $rebalance_command; then
    echo "Failed to rebalance the cluster when scale_in_shard_rebalance_to_zero" >&2
    return 1
  fi
  return 0
}

scale_in_shard_del_node() {
  local available_node="$1"
  local node_to_del_cluster_id="$2"
  del_node_command=$(build_del_node_command "$available_node" "$node_to_del_cluster_id")
  if ! $del_node_command; then
    echo "Failed to delete the node $available_node from the cluster when scale_in_shard_del_node" >&2
    return 1
  fi
  return 0
}

secondary_member_leave_del_node() {
  local available_node="$1"
  local node_to_del_cluster_id="$2"
  local do_forget_node="$3"
  del_node_command=$(build_del_node_command "$available_node" "$node_to_del_cluster_id" "$do_forget_node")
  if ! $del_node_command; then
    echo "Failed to delete the node $available_node from the cluster when secondary_member_leave_del_node" >&2
    return 1
  fi
  return 0
}

secondary_member_leave_del_node_with_retry() {
  local available_node="$1"
  local node_to_del_cluster_id="$2"
  local do_forget_node="$3"
  check_result=$(call_func_with_retry $check_ready_times $retry_delay_second secondary_member_leave_del_node "$available_node" "$node_to_del_cluster_id" "$do_forget_node")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to remove replica when member leave after retry" >&2
    return 1
  fi
  return 0
}

execute_acl_save() {
  local service_port="$1"
  acl_save_command=$(build_acl_save_command "$service_port")
  if ! $acl_save_command; then
    echo "Failed to execute acl save command" >&2
    return 1
  fi
  return 0
}

execute_acl_save_with_retry() {
  local service_port="$1"
  check_result=$(call_func_with_retry $check_ready_times $retry_delay_second execute_acl_save $service_port)
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to execute acl save command after retry" >&2
    return 1
  fi
  return 0
}

check_redis_role() {
  local host=$1
  local port=$2
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    role_info=$(redis-cli $REDIS_CLI_TLS_CMD -h $host -p $port info replication)
  else
    role_info=$(redis-cli $REDIS_CLI_TLS_CMD -h $host -p $port -a "$REDIS_DEFAULT_PASSWORD" info replication)
  fi
  set_xtrace_when_ut_mode_false

  if echo "$role_info" | grep -q "^role:master"; then
    echo "primary"
  elif echo "$role_info" | grep -q "^role:slave"; then
    echo "secondary"
  else
    echo "unknown"
  fi
}

redis_config_get() {
  local host=$1
  local port=$2
  local password=$3
  local command=$4

  local output
  unset_xtrace_when_ut_mode_false
  if ! is_empty "$password"; then
    output=$(redis-cli $REDIS_CLI_TLS_CMD -h "$host" -p "$port" -a "$password" $command)
  else
    output=$(redis-cli $REDIS_CLI_TLS_CMD -h "$host" -p "$port" $command)
  fi
  local status=$?
  set_xtrace_when_ut_mode_false

  if [[ $status -ne 0 ]]; then
    echo "Command failed with status $status." >&2
    return 1
  fi

  if [[ -z "$output" ]]; then
    echo "Command returned no output." >&2
    return 1
  fi

  echo "$output"
  return 0
}

# usage: forget_cluster_node <endpoint_with_port> <node_id> [port]
# Asks every reachable node of the cluster to forget the given node.
# `--cluster call` fans out to all the nodes, so a node that never knew the id answers
# with "Unknown node" - that is expected and not an error. The caller is responsible for
# verifying the outcome with get_cluster_ids, because the fan-out can partially fail.
forget_cluster_node() {
  local endpoint_with_port="$1"
  local node_id="$2"
  local port="${3:-${service_port:-6379}}"
  if is_empty "$node_id"; then
    return 0
  fi
  unset_xtrace_when_ut_mode_false
  forget_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD -p ${port} --cluster call ${endpoint_with_port} cluster forget ${node_id}"
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    forget_command="${forget_command} -a ${REDIS_DEFAULT_PASSWORD}"
  fi
  logging_mask_forget_command=${forget_command/$REDIS_DEFAULT_PASSWORD/********}
  echo "forget node command: $logging_mask_forget_command"
  forget_output=$($forget_command 2>&1) || true
  set_xtrace_when_ut_mode_false
  echo "$forget_output"
  # A node id with a line break in it (two ids passed at once) is rejected by redis with
  # "wrong number of arguments" and nothing gets forgotten. Catch it explicitly instead of
  # ignoring the output and hanging in the add-node call below.
  if echo "$forget_output" | grep -qi "wrong number of arguments"; then
    echo "Failed to forget node ${node_id}: ${forget_output}" >&2
    return 1
  fi
  return 0
}

forget_fail_node_when_cluster_is_ok() {
  local host=$1
  local port=$2
  unset_xtrace_when_ut_mode_false
  cluster_info=$(get_cluster_info_with_retry "$host" "$port")
  cluster_state=$(echo "$cluster_info" | awk -F: '/cluster_state/{print $2}' | tr -d '[:space:]')
  if [[ "$cluster_state" != "ok" ]]; then
    echo "Cluster state is not ok, skip forget fail node"
    set_xtrace_when_ut_mode_false
    return 0
  fi
  cluster_nodes_info=$(get_cluster_nodes_info "$host" "$port")
  while read -r line; do
    if is_empty "$line"; then
      continue
    fi
    node_id=$(echo "$line" | awk '{print $1}')
    # The third column is a comma separated flag list, for example "master,fail" or
    # "slave,fail?", so comparing it with "fail" for equality never matches. Only the
    # confirmed fail state is handled here: "fail?" is just PFAIL (the node may still be
    # reachable and must not be kicked out of the cluster).
    node_flags=$(echo "$line" | awk '{print $3}')
    if [[ ",${node_flags}," == *",fail,"* ]]; then
      echo "Forgetting failed node ${node_id} (${node_flags}) from the cluster"
      forget_cluster_node "$host:$port" "$node_id" "$port" || true
    fi
  done <<< "$cluster_nodes_info"
  set_xtrace_when_ut_mode_false
}
