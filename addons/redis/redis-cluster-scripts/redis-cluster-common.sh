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

# usage: parse_host_ip_from_built_in_envs <pod_name>
# $KB_CLUSTER_COMPONENT_POD_NAME_LIST and $KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST are built-in envs in KubeBlocks postProvision lifecycle action.
# TODO: the built-in envs will be removed in the future.
parse_host_ip_from_built_in_envs() {
  local given_pod_name="$1"
  local all_pod_name_list="$2"
  local all_pod_host_ip_list="$3"

  if is_empty "$all_pod_name_list" || is_empty "$all_pod_host_ip_list"; then
    echo "Error: Required environment variables all_pod_name_list or all_pod_host_ip_list are not set." >&2
    return 1
  fi

  pod_name_list=($(split "$all_pod_name_list" ","))
  pod_ip_list=($(split "$all_pod_host_ip_list" ","))
  while [ -n "${pod_name_list[0]}" ]; do
    pod_name="${pod_name_list[0]}"
    host_ip="${pod_ip_list[0]}"
    if equals "$pod_name" "$given_pod_name"; then
      echo "$host_ip"
      return 0
    fi

    if equals "${pod_name_list[-1]}" "$pod_name"; then
      pod_name_list=()
      pod_ip_list=()
    else
      pod_name_list=("${pod_name_list[@]:1}")
      pod_ip_list=("${pod_ip_list[@]:1}")
    fi
  done

  echo "parse_host_ip_from_built_in_envs the given pod name $given_pod_name not found." >&2
  return 1
}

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

# Keep the release-1.0 scale-in lookup above unchanged. During postProvision
# an incomplete hostNetwork table must not route a probe to a different shard.
get_post_provision_service_port() {
  local mapping shard component="${1%-*}"
  local -a port_mappings
  if [[ -n "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT" ]]; then
    IFS=',' read -ra port_mappings <<< "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT"
    for mapping in "${port_mappings[@]}"; do
      shard=${mapping%%:*}
      if [[ ( -n "$CLUSTER_NAME" && "$component" == "$CLUSTER_NAME-$shard" ) ||
            ( -z "$CLUSTER_NAME" && "$component" == *-"$shard" ) ]]; then
        echo "${mapping#*:}"
        return 0
      fi
    done
    return 1
  fi
  echo "${REDIS_CLUSTER_HOST_NETWORK_PORT:-${SERVICE_PORT:-6379}}"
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
    cluster_id=$(echo "$cluster_nodes_info" | grep -F "${pod_fqdn}" | awk '{print $1}' | head -n 1)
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
    echo "$cluster_nodes_info" | grep -F "${pod_fqdn}" | awk '{print $1}' | sort -u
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
  if [ "$(echo "$cluster_nodes_info" | wc -l)" -gt 1 ] && echo "$cluster_nodes_info" | grep -q "$node_name"; then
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

# Use a short, single-attempt probe. redis-cli can return success for a Redis
# error reply, so callers must also validate stdout.
cluster_probe_cli() {
  unset_xtrace_when_ut_mode_false
  local -a args=()
  local rc=0
  read -ra args <<< "$REDIS_CLI_TLS_CMD"
  if [[ -n "$REDIS_DEFAULT_PASSWORD" ]]; then
    args+=(-a "$REDIS_DEFAULT_PASSWORD")
  fi
  timeout "${probe_timeout:-5}" redis-cli "${args[@]}" "$@" || rc=$?
  set_xtrace_when_ut_mode_false
  return "$rc"
}

# Both views count slots the same way. Open-slot annotations are local to
# "myself", so a clean master table alone cannot establish cluster stability.
parse_cluster_nodes() {
  awk -v mode="$1" '
    function valid_id(id) { return length(id) == 40 && id ~ /^[0-9a-fA-F]+$/ }
    NF {
      flags = "," $3 ","
      if (mode == "self") {
        if (!index(flags, ",myself,")) next
        if (++seen > 1) exit 1
      } else if (!index(flags, ",master,") || flags ~ /,fail[?]?,/) next
      if (NF < 8 || !valid_id($1)) exit 1
      if (index(flags, ",master,")) {
        if (index(flags, ",slave,") || $4 != "-") exit 1
        role = "master"
      } else if (index(flags, ",slave,") && valid_id($4)) {
        role = "slave"
      } else exit 1
      slots = imp = mig = 0
      for (i = 9; i <= NF; i++) {
        if ($i ~ /^[0-9]+$/ && $i < 16384) slots++
        else if ($i ~ /^[0-9]+-[0-9]+$/) {
          split($i, ends, "-")
          if (ends[2]+0 < ends[1]+0 || ends[2]+0 >= 16384) exit 1
          slots += ends[2] - ends[1] + 1
        } else if ($i ~ /^\[[0-9]+-<-[0-9a-fA-F]+\]$/) imp = 1
        else if ($i ~ /^\[[0-9]+->-[0-9a-fA-F]+\]$/) mig = 1
        else exit 1
      }
      if (slots > 16384) exit 1
      if (mode == "self") print $1, role, $4, slots, imp, mig, $2
      else print $1, slots, imp, mig
    }
    END { if (mode == "self" && seen != 1) exit 1 }
  '
}

# The optional pod key retains the same NODES snapshot for address and ID
# checks. Call directly (without command substitution) when filling the cache.
declare -gA g_probe_class g_probe_line g_probe_announce g_probe_nodes
probe_cluster_node() {
  local host="$1" port="$2" pod="${3:-}" info nodes key value parsed
  local state known assigned size cepoch id role master slots imp mig addr line
  [[ -n "$host" && "$port" =~ ^[0-9]+$ ]] || return 1
  info=$(cluster_probe_cli -h "$host" -p "$port" cluster info) || return 1
  while IFS=: read -r key value; do
    case "$key" in
      cluster_state) state=$value ;;
      cluster_known_nodes) known=$value ;;
      cluster_slots_assigned) assigned=$value ;;
      cluster_size) size=$value ;;
      cluster_current_epoch) cepoch=$value ;;
    esac
  done <<< "${info//$'\r'/}"
  [[ "$state" == ok || "$state" == fail ]] || return 1
  [[ "$known" =~ ^[1-9][0-9]*$ && "$assigned" =~ ^[0-9]+$ &&
     "$size" =~ ^[0-9]+$ && "$cepoch" =~ ^[0-9]+$ ]] || return 1

  nodes=$(cluster_probe_cli -h "$host" -p "$port" cluster nodes) || return 1
  nodes=${nodes//$'\r'/}
  parsed=$(parse_cluster_nodes self <<< "$nodes") || return 1
  read -r id role master slots imp mig addr <<< "$parsed"
  line="state=$state known=$known assigned=$assigned size=$size cepoch=$cepoch id=$id role=$role master=$master slots=$slots imp=$imp mig=$mig"
  if [[ -n "$pod" ]]; then
    g_probe_line[$pod]=$line
    g_probe_nodes[$pod]=$nodes
    addr=${addr%%,*}
    addr=${addr%%@*}
    # Fresh nodes may not have an announce host yet. Never write via :port.
    if [[ ! "$addr" =~ ^.+:[1-9][0-9]*$ ]]; then addr=""; fi
    g_probe_announce[$pod]=$addr
  fi
  echo "$line"
}

# Parse only the key=value record produced above, without eval.
read_node_view() {
  local -n result="$2"
  local -a fields
  local field
  result=()
  read -ra fields <<< "$1"
  for field in "${fields[@]}"; do
    result[${field%%=*}]=${field#*=}
  done
}

classify_node_view() {
  local -A v
  read_node_view "$1" v
  if [[ ${v[known]} == 1 ]]; then
    if [[ ${v[assigned]} == 0 && ${v[cepoch]} == 0 ]]; then
      echo fresh
    else
      echo dirty
    fi
  elif [[ ${v[state]} == ok && ${v[assigned]} == 16384 && ${v[size]} -ge 3 ]]; then
    echo healthy
  else
    echo forming
  fi
}

cache_cluster_pod() {
  local pod="$1" host="$2" port="$3"
  if [[ -n "${g_probe_class[$pod]}" ]]; then return 0; fi
  if probe_cluster_node "$host" "$port" "$pod" >/dev/null; then
    g_probe_class[$pod]=$(classify_node_view "${g_probe_line[$pod]}")
  else
    g_probe_class[$pod]=unknown
  fi
}

list_sorted_shards() {
  local names
  names=$(get_all_shards_components) || return 1
  [[ -n "$names" ]] || return 1
  tr ',' '\n' <<< "$names" | LC_ALL=C sort -u
}

get_bootstrap_leader_shard() {
  local names="${1:-}"
  if [[ -z "$names" ]]; then names=$(list_sorted_shards) || return 1; fi
  echo "${names%%$'\n'*}"
}

list_shard_endpoints() {
  local shard="$1" cluster="${CLUSTER_NAME:-${CURRENT_SHARD_COMPONENT_NAME%-"$CURRENT_SHARD_COMPONENT_SHORT_NAME"}}" pod fqdn port
  local -a fqdns
  [[ -n "$cluster" && -n "$shard" ]] || return 1
  IFS=, read -ra fqdns <<< "${post_provision_fqdns-$(get_all_shards_pod_fqdns)}"
  for fqdn in "${fqdns[@]}"; do
    pod=${fqdn%%.*}
    [[ "$pod" =~ ^"$cluster-$shard-"[0-9]+$ ]] || continue
    port=$(get_post_provision_service_port "$pod") || port=""
    printf '%s %s %s %s\n' "${pod##*-}" "$pod" "$fqdn" "$port"
  done | LC_ALL=C sort -n | cut -d' ' -f2-
}

find_healthy_anchor() {
  local exclude_shard="$1" shard pod host port
  local -A v
  g_anchor_host="" g_anchor_port="" g_anchor_id="" g_anchor_announce=""
  while read -r shard; do
    [[ "$shard" != "$exclude_shard" ]] || continue
    while read -r pod host port; do
      cache_cluster_pod "$pod" "$host" "$port"
      if [[ ${g_probe_class[$pod]} == healthy ]]; then
        read_node_view "${g_probe_line[$pod]}" v
        g_anchor_host=$host g_anchor_port=$port g_anchor_id=${v[id]}
        g_anchor_announce=${g_probe_announce[$pod]}
        echo "$g_anchor_host $g_anchor_port $g_anchor_id"
        return 0
      fi
    done < <(list_shard_endpoints "$shard")
  done < <(list_sorted_shards)
  return 1
}

# Bootstrap can finish between the local fresh probes and anchor discovery.
# Compare only the ID column of that later snapshot before writing anything.
current_shard_absent_from_anchor() {
  local anchor_pod="${g_anchor_host%%.*}" pod id
  local -A local_ids=() view
  [[ -n "$anchor_pod" && -n "${g_probe_nodes[$anchor_pod]}" ]] || return 1
  while read -r pod _; do
    read_node_view "${g_probe_line[$pod]}" view
    [[ ${view[id]} =~ ^[0-9a-fA-F]{40}$ ]] || return 1
    local_ids[${view[id]}]=1
  done <<< "$cur_endpoints"
  while read -r id _; do
    [[ -n "$id" ]] || continue
    [[ -z "${local_ids[$id]}" ]] || return 1
  done <<< "${g_probe_nodes[$anchor_pod]}"
  return 0
}

slot_target_and_tol() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]] || return 1
  local target=$((16384 / $1)) tol
  tol=$(((target + 49) / 50 + 1))
  echo "$target $tol $((target - tol))"
}

# Order the start of migrations. A manually rebalanced primary may stay
# below the new shard's target indefinitely, even though it already owns slots.
is_my_reshard_turn() {
  local self="$1" shard pod host port ready
  local -A v
  while read -r shard; do
    [[ "$shard" != "$self" ]] || return 0
    ready=false
    while read -r pod host port; do
      cache_cluster_pod "$pod" "$host" "$port"
      [[ ${g_probe_class[$pod]} == healthy ]] || continue
      read_node_view "${g_probe_line[$pod]}" v
      if [[ ${v[role]} == master && ${v[slots]} -gt 0 ]]; then
        ready=true
        break
      fi
    done < <(list_shard_endpoints "$shard")
    if [[ $ready == false ]]; then
      echo "Waiting for shard $shard to have a healthy primary with slots" >&2
      return 1
    fi
  done < <(list_sorted_shards)
  return 1
}

get_master_slot_table() {
  local nodes
  nodes=$(cluster_probe_cli -h "$1" -p "$2" cluster nodes) || return 1
  [[ -n "$nodes" ]] || return 1
  parse_cluster_nodes masters <<< "${nodes//$'\r'/}"
}

pick_reshard_donor() {
  local target="$3" self_id="$4" table id slots imp mig donor="" surplus=0
  table=$(get_master_slot_table "$1" "$2") || return 1
  while read -r id slots imp mig; do
    [[ -n "$id" && "$id" != "$self_id" && $imp == 0 && $mig == 0 ]] || continue
    if (( slots - target > surplus )); then
      donor=$id
      surplus=$((slots - target))
    fi
  done <<< "$table"
  [[ -n "$donor" ]] || return 1
  echo "$donor $surplus"
}

cluster_check_stable() {
  local check
  check=$(cluster_probe_cli --cluster check "$1:$2" -p "$2" 2>&1) || return 1
  [[ "$check" == *"All 16384 slots covered"* &&
     "$check" != *"[ERR]"* &&
     "$check" != *"[WARNING] The following slots are open"* &&
     "$check" != *"has slots in importing state"* &&
     "$check" != *"has slots in migrating state"* ]]
}

# Resolve a cluster-manager write address. Probes always use the pod's own
# FQDN and service port, independent of how Redis advertises the node.
resolve_pod_announce_endpoint() {
  local fqdn="$1" default_mode="$2" pod="${1%%.*}" cluster component shard port host
  local combined="${ALL_SHARDS_ADVERTISED_PORT:-$ALL_SHARDS_LB_ADVERTISED_PORT}"
  local advertised="${CURRENT_SHARD_ADVERTISED_PORT:-$CURRENT_SHARD_LB_ADVERTISED_PORT}"
  local entry svc_port service_port config rc=0
  local -a mappings
  [[ "$pod" =~ -[0-9]+$ ]] || return 1
  service_port=$(get_post_provision_service_port "$pod") || return 1
  port=$service_port
  if [[ -n "$combined" ]]; then
    cluster=${CLUSTER_NAME:-${CURRENT_SHARD_COMPONENT_NAME%-"$CURRENT_SHARD_COMPONENT_SHORT_NAME"}}
    component=${pod%-*}
    [[ -n "$cluster" && "$component" == "$cluster-"* ]] || return 1
    shard=${component#"$cluster-"}
    advertised=""
    IFS='.' read -ra mappings <<< "$combined"
    for entry in "${mappings[@]}"; do
      if [[ ${entry%%@*} == "$shard" ]]; then
        advertised=${entry#*@}
        break
      fi
    done
    [[ -n "$advertised" ]] || return 1
  elif [[ -n "$advertised" ]]; then
    # Current-shard ports are indexed by ordinal only, which repeats across shards.
    component=${CURRENT_SHARD_COMPONENT_NAME:-$CLUSTER_NAME-$CURRENT_SHARD_COMPONENT_SHORT_NAME}
    [[ ${pod%-*} == "$component" ]] || return 1
  fi
  if [[ -n "$advertised" ]]; then
    svc_port=$(parse_advertised_svc_and_port "$pod" "$advertised" true) || return 1
    port=${svc_port##*:}
    host=$(extract_lb_host_by_svc_name "${svc_port%:*}")
    if [[ -n "$host" ]]; then
      echo "$host:6379"
      return 0
    fi
  elif [[ "$default_mode" == fqdn && -z "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT" &&
          -z "$REDIS_CLUSTER_HOST_NETWORK_PORT" ]]; then
    host=$fqdn
  fi
  [[ "$port" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ -z "$host" ]]; then
    unset_xtrace_when_ut_mode_false
    config=$(redis_config_get "$fqdn" "$service_port" "$REDIS_DEFAULT_PASSWORD" "config get cluster-announce-ip") || rc=$?
    set_xtrace_when_ut_mode_false
    [[ $rc == 0 && "$config" == *$'\n'* ]] || return 1
    host=${config#*$'\n'}
    [[ -n "$host" && "$host" != *[[:space:]]* ]] || return 1
  fi
  echo "$host:$port"
}

cluster_decision() {
  echo "decision: step=$1 action=$2 reason=$3"
}

prepare_cluster_round() {
  local self="$CURRENT_SHARD_COMPONENT_SHORT_NAME" names tol
  g_probe_class=() g_probe_line=() g_probe_announce=() g_probe_nodes=()
  if ! names=$(list_sorted_shards) || [[ -z "$names" ]]; then
    echo "decision-input: shards= self=$self leader= N=0 T= L="
    cluster_decision 1 wait missing_shards
    return 1
  fi
  # The built-in KB_CLUSTER_* lists are ordered pairs used by preTerminate.
  # Share only this round's cmpd FQDNs with the probes and the ACL subshell.
  post_provision_fqdns=$(get_all_shards_pod_fqdns) || return 1
  mapfile -t shards <<< "$names"
  leader=$(get_bootstrap_leader_shard "$names") || return 1
  read -r target tol threshold < <(slot_target_and_tol "${#shards[@]}") || return 1
  echo "decision-input: shards=${names//$'\n'/,} self=$self leader=$leader N=${#shards[@]} T=$target L=$threshold"
  if [[ -z "$self" || $'\n'"$names"$'\n' != *$'\n'"$self"$'\n'* ]]; then
    cluster_decision 1 wait missing_local_shard
    return 1
  fi
  return 0
}

# Inspect all local pods before any writes. After a partial MEET more than
# one zero-slot master can be visible, even after a failover to ordinal 1.
inspect_current_shard() {
  local pod host port class dirty="" owners=0 score best=0
  local -A followed=() v
  cur_master_pod="" cur_master_id="" cur_master_announce=""
  cur_fresh=0 cur_unknown=0 cur_count=0
  cur_endpoints=$(list_shard_endpoints "$CURRENT_SHARD_COMPONENT_SHORT_NAME")
  if [[ -z "$cur_endpoints" || -z "$CURRENT_SHARD_POD_FQDN_LIST" ]]; then
    cluster_decision 1 wait no_local_pods
    return 1
  fi
  while read -r pod host port; do
    cache_cluster_pod "$pod" "$host" "$port"
    cur_count=$((cur_count + 1))
    class=${g_probe_class[$pod]}
    case "$class" in
      fresh) cur_fresh=$((cur_fresh + 1)) ;;
      unknown) cur_unknown=$((cur_unknown + 1)) ;;
      dirty)
        read_node_view "${g_probe_line[$pod]}" v
        dirty+=" $pod assigned=${v[assigned]} epoch=${v[cepoch]}"
        ;;
      healthy|forming)
        read_node_view "${g_probe_line[$pod]}" v
        if [[ ${v[role]} == slave ]]; then
          followed[${v[master]}]=1
        elif (( v[slots] > 0 )); then
          owners=$((owners + 1))
        fi
        ;;
    esac
  done <<< "$cur_endpoints"
  if [[ -n "$dirty" ]]; then
    cluster_decision 1 fail_closed "dirty$dirty" >&2
    return 1
  fi
  while read -r pod host port; do
    [[ ${g_probe_class[$pod]} == healthy ]] || continue
    read_node_view "${g_probe_line[$pod]}" v
    [[ ${v[role]} == master ]] || continue
    score=1
    if (( v[slots] > 0 )); then
      score=3
    elif [[ -n "${followed[${v[id]}]}" ]]; then
      score=2
    fi
    (( score > best )) || continue
    best=$score
    cur_master_pod=$pod cur_master_id=${v[id]} cur_master_slots=${v[slots]}
    cur_master_imp=${v[imp]} cur_master_mig=${v[mig]}
    cur_master_view_host=$host cur_master_view_port=$port
    cur_master_announce=${g_probe_announce[$pod]}
  done <<< "$cur_endpoints"

  if [[ -z "$cur_master_pod" ]]; then
    if (( cur_fresh + cur_unknown == cur_count )); then return 0; fi
    cluster_decision 1 wait no_healthy_master
    return 1
  fi
  if (( owners > 1 || (owners == 1 && cur_master_slots == 0) )); then
    cluster_decision 1 fail_closed conflicting_slot_owners >&2
    return 1
  fi
  local parent
  for parent in "${!followed[@]}"; do
    if [[ "$parent" != "$cur_master_id" ]]; then
      cluster_decision 1 fail_closed "foreign_master=$parent" >&2
      return 1
    fi
  done
  if (( cur_master_imp || cur_master_mig )) || [[ -z "$cur_master_announce" ]]; then
    cluster_decision 1 wait "master=$cur_master_pod imp=$cur_master_imp mig=$cur_master_mig announce=$cur_master_announce" >&2
    return 1
  fi
  return 0
}

confirm_shard_replica() {
  local host="$1" port="$2" master_id="$3" attempt line
  local deadline=$((SECONDS + 10)) remaining probe_timeout="${probe_timeout:-5}"
  local -A v
  # Keep an iteration limit too: unit tests skip the sleep.
  for attempt in {1..10}; do
    (( SECONDS + 1 < deadline )) || return 1
    sleep_when_ut_mode_false 1
    # Reserve a second for the whole-second clock, then split the rest
    # between INFO and NODES. A zero timeout would disable the limit.
    remaining=$((deadline - SECONDS - 1))
    (( remaining >= 2 )) || return 1
    if (( probe_timeout <= 0 || 2 * probe_timeout > remaining )); then
      probe_timeout=$((remaining / 2))
    fi
    if line=$(probe_cluster_node "$host" "$port"); then
      (( SECONDS < deadline )) || return 1
      read_node_view "$line" v
      if [[ ${v[role]} == slave && ${v[master]} == "$master_id" &&
            $(classify_node_view "$line") == healthy ]]; then
        return 0
      fi
    fi
  done
  return 1
}

ensure_current_shard_replicas() {
  local anchor="$1" master_id="$2" pod host port address reply pending=0
  local -A v
  while read -r pod host port; do
    [[ "$pod" != "$cur_master_pod" ]] || continue
    case "${g_probe_class[$pod]}" in
      unknown) pending=1; continue ;;
      fresh)
        address=$(get_pod_announce_endpoint "$host") || return 1
        cluster_decision 1 attach "add_replica=$pod"
        secondary_replicated_to_primary "$address" "$anchor" "$master_id" || return 1
        ;;
      healthy|forming)
        read_node_view "${g_probe_line[$pod]}" v
        # Compare the whole ID column as a string, including all-numeric IDs.
        if ! awk -v id="${v[id]}" '("id:" $1) == ("id:" id) { found=1 } END { exit !found }' \
          <<< "${g_probe_nodes[$cur_master_pod]}"; then
          pending=1
          continue
        fi
        if [[ ${v[role]} == slave ]]; then
          [[ ${v[master]} == "$master_id" ]] || return 1
          if [[ ${g_probe_class[$pod]} != healthy ]]; then pending=1; fi
          continue
        fi
        # The earlier add-node may have completed MEET but not REPLICATE.
        # Only convert a slotless member of this exact cluster.
        (( v[slots] == 0 && v[imp] == 0 && v[mig] == 0 )) || return 1
        cluster_decision 1 attach "replicate=$pod"
        reply=$(cluster_probe_cli -h "$host" -p "$port" cluster replicate "$master_id") || return 1
        [[ "$reply" == OK ]] || return 1
        ;;
      *) return 1 ;;
    esac
    confirm_shard_replica "$host" "$port" "$master_id" || pending=1
  done <<< "$cur_endpoints"
  return "$pending"
}

# Called with tracing disabled. The join condition suppresses errexit, and
# redis-cli can exit successfully even when Redis reports an error.
copy_redis_cluster_acl() {
  local fqdn port cluster_info cluster_state acl_list rule reply
  local -a pods targets tokens rules=()
  IFS=, read -ra pods <<< "${post_provision_fqdns-$(get_all_shards_pod_fqdns)}"
  IFS=, read -ra targets <<< "$CURRENT_SHARD_POD_FQDN_LIST"
  for fqdn in "${pods[@]}"; do
    [[ ",$CURRENT_SHARD_POD_FQDN_LIST," == *",$fqdn,"* ]] && continue
    port=$(get_post_provision_service_port "${fqdn%%.*}") || continue
    [[ "$port" =~ ^[1-9][0-9]*$ ]] || continue
    cluster_info=$(get_cluster_info_with_retry "$fqdn" "$port") || continue
    cluster_state=$(awk -F: '$1 == "cluster_state" && NF == 2 {print $2}' <<< "${cluster_info//$'\r'/}") || continue
    equals "$cluster_state" "ok" || continue
    acl_list=$(cluster_probe_cli -h "$fqdn" -p "$port" ACL LIST) || continue

    # Validate the complete reply before writing any users to this shard.
    while IFS= read -r rule; do
      [[ -n "$rule" ]] || continue
      if [[ ! "$rule" =~ ^user[[:space:]]+[^[:space:]]+ ]]; then
        rules=()
        break
      fi
      rules+=("$rule")
    done <<< "${acl_list//$'\r'/}"
    (( ${#rules[@]} > 0 )) && break
  done
  if (( ${#rules[@]} == 0 )); then
    echo "Failed to get ACL LIST from other shard pods" >&2
    return 1
  fi

  for rule in "${rules[@]}"; do
    read -ra tokens <<< "$rule"
    [[ ${tokens[1]} == default ]] && continue
    for fqdn in "${targets[@]}"; do
      if ! reply=$(cluster_probe_cli -h "$fqdn" -p "$SERVICE_PORT" ACL SETUSER "${tokens[@]:1}") ||
         [[ ${reply//$'\r'/} != OK ]]; then
        echo "ACL SETUSER failed on $fqdn" >&2
        return 1
      fi
      if ! reply=$(cluster_probe_cli -h "$fqdn" -p "$SERVICE_PORT" ACL SAVE) ||
         [[ ${reply//$'\r'/} != OK ]]; then
        echo "ACL SAVE failed on $fqdn" >&2
        return 1
      fi
    done
  done
  return 0
}

declare -gA initialize_redis_cluster_primary_nodes
gen_initialize_redis_cluster_primary_node() {
  local shard endpoints pod fqdn port address
  initialize_redis_cluster_primary_nodes=()
  for shard in "${shards[@]}"; do
    endpoints=$(list_shard_endpoints "$shard") || return 1
    [[ -n "$endpoints" ]] || return 1
    read -r pod fqdn port <<< "$endpoints"
    [[ ${g_probe_class[$pod]} == fresh ]] || return 1
    address=$(get_pod_announce_endpoint "$fqdn") || return 1
    initialize_redis_cluster_primary_nodes[$shard]=$address
  done
}

# Reuse the topology scan from step 2. A fresh cluster view alone does not
# establish that a candidate primary has an empty database.
bootstrap_redis_cluster_as_leader() {
  local class shard pod fqdn port dbsize
  local -a addresses=()
  local -A counts=([dirty]=0 [forming]=0 [unknown]=0 [fresh]=0)
  for class in "${g_probe_class[@]}"; do
    counts[$class]=$((counts[$class] + 1))
  done
  if [[ "$CURRENT_SHARD_COMPONENT_SHORT_NAME" != "$leader" ]]; then
    cluster_decision 3 wait "leader=$leader fresh=${counts[fresh]} unknown=${counts[unknown]} dirty=${counts[dirty]} forming=${counts[forming]}"
    return 1
  fi
  if (( counts[dirty] || counts[forming] )); then
    cluster_decision 3 fail_closed dirty_or_forming_cluster >&2
    return 1
  fi
  if (( counts[unknown] || ${#shards[@]} < 3 || counts[fresh] != ${#g_probe_class[@]} )); then
    cluster_decision 3 wait initial_pods_not_ready
    return 1
  fi
  if ! gen_initialize_redis_cluster_primary_node; then
    cluster_decision 3 wait missing_primary_endpoint
    return 1
  fi
  for shard in "${shards[@]}"; do
    # Use the same lowest ordinal as create, but probe its internal endpoint.
    if ! read -r pod fqdn port < <(list_shard_endpoints "$shard") ||
       ! dbsize=$(cluster_probe_cli -h "$fqdn" -p "$port" dbsize); then
      cluster_decision 3 wait "dbsize_probe_failed shard=$shard"
      return 1
    fi
    dbsize=${dbsize//$'\r'/}
    if [[ ! "$dbsize" =~ ^(0|[1-9][0-9]*)$ ]]; then
      cluster_decision 3 wait "invalid_dbsize pod=$pod"
      return 1
    fi
    if [[ $dbsize != 0 ]]; then
      cluster_decision 3 fail_closed "nonempty_primary pod=$pod dbsize=$dbsize" >&2
      return 1
    fi
    addresses+=("${initialize_redis_cluster_primary_nodes[$shard]}")
  done
  cluster_decision 3 create primaries_only
  if ! create_redis_cluster "${addresses[*]}"; then
    cluster_decision 3 wait create_failed
  fi
  return 1
}

build_redis_cluster_create_command() {
  local primary_nodes="$1"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    initialize_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes --cluster-yes"
    logging_mask_initialize_command="$initialize_command"
  else
    initialize_command="timeout ${cluster_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes -a $REDIS_DEFAULT_PASSWORD --cluster-yes"
    logging_mask_initialize_command="${initialize_command/"-a $REDIS_DEFAULT_PASSWORD"/-a ********}"
  fi
  echo "initialize cluster command: $logging_mask_initialize_command" >&2
  echo "$initialize_command"
  set_xtrace_when_ut_mode_false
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
    logging_mask_replicated_command="${replicated_command/"-a $REDIS_DEFAULT_PASSWORD"/-a ********}"
  fi
  echo "initialize cluster secondary add-node command: $logging_mask_replicated_command" >&2
  echo "$replicated_command"
  set_xtrace_when_ut_mode_false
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
    logging_mask_add_node_command="${add_node_command/"-a $REDIS_DEFAULT_PASSWORD"/-a ********}"
  fi
  echo "scale out shard primary add-node command: $logging_mask_add_node_command" >&2
  echo "$add_node_command"
  set_xtrace_when_ut_mode_false
}

build_reshard_command() {
  local primary_node_with_port="$1"
  local mapping_primary_cluster_id="$2"
  local slots_per_shard="$3"
  local from_id="${4:-all}"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    reshard_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster reshard $primary_node_with_port --cluster-from $from_id --cluster-to $mapping_primary_cluster_id --cluster-slots $slots_per_shard --cluster-yes"
    logging_mask_reshard_command="$reshard_command"
  else
    reshard_command="timeout ${cluster_data_operation_timeout} redis-cli $REDIS_CLI_TLS_CMD --cluster reshard $primary_node_with_port --cluster-from $from_id --cluster-to $mapping_primary_cluster_id --cluster-slots $slots_per_shard -a $REDIS_DEFAULT_PASSWORD --cluster-yes"
    logging_mask_reshard_command="${reshard_command/"-a $REDIS_DEFAULT_PASSWORD"/-a ********}"
  fi
  echo "scale out shard reshard command: $logging_mask_reshard_command" >&2
  echo "$reshard_command"
  set_xtrace_when_ut_mode_false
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

# Builders log a masked command. Keep the assignment and actual invocation
# outside xtrace too, and restore tracing only after saving the exit status.
run_cluster_manager_command() {
  local command rc=0
  unset_xtrace_when_ut_mode_false
  if command=$("$@"); then
    $command || rc=$?
  else
    rc=1
  fi
  set_xtrace_when_ut_mode_false
  return "$rc"
}

create_redis_cluster() {
  if ! run_cluster_manager_command build_redis_cluster_create_command "$1"; then
    echo "Failed to create Redis Cluster" >&2
    return 1
  fi
  return 0
}

secondary_replicated_to_primary() {
  local secondary_endpoint_with_port="$1"
  local mapping_primary_endpoint_with_port="$2"
  local mapping_primary_cluster_id="$3"
  local replicated_command replicated_output replicated_exit_code=0
  unset_xtrace_when_ut_mode_false
  if replicated_command=$(build_secondary_replicated_command "$secondary_endpoint_with_port" "$mapping_primary_endpoint_with_port" "$mapping_primary_cluster_id"); then
    replicated_output=$($replicated_command 2>&1) || replicated_exit_code=$?
  else
    replicated_exit_code=1
  fi
  set_xtrace_when_ut_mode_false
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
  if ! run_cluster_manager_command build_scale_out_shard_primary_join_command "$scale_out_shard_default_primary_endpoint_with_port" "$exist_available_node"; then
    echo "Failed to add the node $scale_out_shard_default_primary_endpoint_with_port to the cluster when scale_out_shard_primary_join_cluster" >&2
    return 1
  fi
  return 0
}

scale_out_shard_reshard() {
  local primary_node_with_port="$1"
  local mapping_primary_cluster_id="$2"
  local slots_per_shard="$3"
  local from_id="${4:-all}"
  if ! run_cluster_manager_command build_reshard_command "$primary_node_with_port" "$mapping_primary_cluster_id" "$slots_per_shard" "$from_id"; then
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
