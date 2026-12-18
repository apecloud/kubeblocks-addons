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

CLUSTER_OPERATION_TIMEOUT=${CLUSTER_OPERATION_TIMEOUT:-120}
CLUSTER_DATA_OPERATION_TIMEOUT=${CLUSTER_DATA_OPERATION_TIMEOUT:-1800}
SLOT_FIX_QUIESCE_SECONDS=${SLOT_FIX_QUIESCE_SECONDS:-10}
CLUSTER_OP_LOG_DIR=${CLUSTER_OP_LOG_DIR:-/tmp}

# usage: sleep_random_second_when_ut_mode_false <max_time> <min_time>
sleep_random_second_when_ut_mode_false() {
  if [ "false" == "$ut_mode" ]; then
    local max_time="$1"
    local min_time="$2"
    local random_time=$((RANDOM % (max_time - min_time + 1) + min_time))
    echo "Sleeping for $random_time seconds"
    sleep "$random_time"
  fi
}

# usage: parse_host_ip_from_built_in_envs <pod_name> <pod_name_list> <pod_host_ip_list>
# Kept for scripts that pass an explicit pod-name/IP mapping.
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
## - ALL_SHARDS_POD_NAME_LIST_SHARD_98X="falkordb-shard-98x-0,falkordb-shard-98x-1"
## - ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7="falkordb-shard-cq7-0,falkordb-shard-cq7-1"
## - ALL_SHARDS_POD_NAME_LIST_SHARD_HY7="falkordb-shard-hy7-0,falkordb-shard-hy7-1"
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
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_98X="falkordb-shard-98x-0.falkordb-shard-98x-headless.default.cluster.local,falkordb-shard-98x-1.falkordb-shard-98x-headless.default.cluster.local"
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_CQ7="falkordb-shard-cq7-0.falkordb-shard-cq7-headless.default.cluster.local,falkordb-shard-cq7-1.falkordb-shard-cq7-headless.default.cluster.local"
## - ALL_SHARDS_POD_FQDN_LIST_SHARD_HY7="falkordb-shard-hy7-0.falkordb-shard-hy7-headless.default.cluster.local,falkordb-shard-hy7-1.falkordb-shard-hy7-headless.default.cluster.local"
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
  local service_port="$1"
  unset_xtrace_when_ut_mode_false
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    redis-cli $REDIS_CLI_TLS_CMD -h 127.0.0.1 -p "$service_port" -a "$REDIS_DEFAULT_PASSWORD" shutdown
  else
    redis-cli $REDIS_CLI_TLS_CMD -h 127.0.0.1 -p "$service_port" shutdown
  fi
  set_xtrace_when_ut_mode_false
  echo "shutdown falkordb server succeeded!"
}

# Keep credentials out of argv and preserve the caller's shell options.
redis_cli_with_auth() (
  set +x
  local -a tls_args wrapper=()
  if [[ "$1" == --timeout ]]; then
    wrapper=(timeout "$2")
    shift 2
  fi
  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  if [[ -n "${REDIS_DEFAULT_PASSWORD:-}" ]]; then
    export REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
  else
    unset REDISCLI_AUTH
  fi
  "${wrapper[@]}" redis-cli "${tls_args[@]}" "$@"
)

check_redis_server_ready() {
  local output
  if ! output=$(redis_cli_with_auth -h "$1" -p "$2" ping) || [[ "$output" != PONG ]]; then
    echo "Failed to ping FalkorDB at $1:$2" >&2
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
      if [[ "$target_pod_name" == *"$shard_name-"* ]]; then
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
  redis_cli_with_auth -h "$1" -p "$2" cluster info
}

get_cluster_nodes_info() {
  redis_cli_with_auth -h "$1" -p "$2" cluster nodes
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
    cluster_id=$(echo "$cluster_nodes_info" | grep "${pod_fqdn}" | awk '{print $1}')
  else
    cluster_id=$(echo "$cluster_nodes_info" | grep "myself" | awk '{print $1}')
  fi
  echo "$cluster_id"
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

# Return 1 for an absent member, 2 for a failed query (never add on a read error).
check_node_in_cluster() {
  local nodes
  if ! nodes=$(get_cluster_nodes_info "$1" "$2"); then
    echo "Failed to get cluster nodes info in check_node_in_cluster" >&2
    return 2
  fi
  awk -v pod="$3" '
    NF {
      split($2, addr, ",")
      split(addr[2], name, ".")
      if (("," $3 ",") ~ /,myself,/) self = 1
      if ($1 == pod || addr[2] == pod || name[1] == pod) found = 1
      count++
    }
    END {
      if (!self) exit 2
      if (count < 2 || !found) exit 1
    }
  ' <<< "$nodes"
}

send_cluster_meet_with_retry() {
  local primary_endpoint="$1"
  local primary_port="$2"
  local announce_ip="$3"
  local announce_port="$4"
  local announce_bus_port="$5"
  send_cluster_meet_result=$(call_func_with_retry $retry_times $retry_delay_second send_cluster_meet "$primary_endpoint" "$primary_port" "$announce_ip" "$announce_port" "$announce_bus_port")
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
    check=$(redis-cli $REDIS_CLI_TLS_CMD --cluster check "$node_endpoint_wth_port" -p "$cluster_service_port" -a "$REDIS_DEFAULT_PASSWORD" )
  fi
  set_xtrace_when_ut_mode_false
  if contains "$check" "All 16384 slots covered"; then
    return 0
  else
    return 1
  fi
}

# Usage: run_redis_cli_cluster_op <timeout_seconds> <log_name> <redis-cli args...>
# Use a subshell so every exit path restores xtrace and authentication.
run_redis_cli_cluster_op() (
  set +x
  local limit="$1" op="$2" rc=0
  local log="$CLUSTER_OP_LOG_DIR/falkordb-cluster-$op.log"
  shift 2
  umask 077
  : > "$log" || return 1
  if ! command -v timeout >/dev/null 2>&1; then
    echo "timeout is required for cluster $op" >&2
    return 1
  fi
  redis_cli_with_auth --timeout "$limit" "$@" </dev/null >"$log" 2>&1 || rc=$?
  if (( rc == 124 )); then
    echo "Cluster $op timed out after ${limit}s" >&2
  elif (( rc != 0 )); then
    echo "Cluster $op exited with status $rc" >&2
  fi
  # Authentication is passed only through the environment. Also guard
  # against a server echoing it in a diagnostic, without putting it in argv.
  if [[ -n "${REDIS_DEFAULT_PASSWORD:-}" ]] && grep -Fq -f <(printf '%s\n' "$REDIS_DEFAULT_PASSWORD") "$log"; then
    local contents
    contents=$(<"$log")
    printf '%s\n' "${contents//"$REDIS_DEFAULT_PASSWORD"/********}" > "$log" || return 1
  fi
  # The rebuild path also inspects this output on add-node failure.
  tail -n 20 "$log"
  return "$rc"
)

# Only open-slot diagnostics are repairable. Ignore the normal
# ">>> Check for open slots..." progress line and inspect the entire sample.
get_open_slots_signature() {
  local lines
  lines=$(awk '
    /\[OK\] All nodes agree about slots configuration/ { agree = 1 }
    /\[OK\] All 16384 slots covered/ { covered = 1 }
    /\[ERR\]|slots are missing|Not all 16384 slots|Could not connect|unreachable/ { bad = 1 }
    /The following slots are open:|has slots in (importing|migrating) state/ { print; next }
    /\[WARNING\]/ { bad = 1 }
    END { if (bad || !agree || !covered) exit 1 }
  ' "$CLUSTER_OP_LOG_DIR/falkordb-cluster-check.log") || return 1
  LC_ALL=C sort <<< "$lines"
}

check_slots_stable() {
  local rc=0
  # Reset on every sample, including timeout or an incomplete check.
  open_slots_signature=""
  run_redis_cli_cluster_op "$CLUSTER_OPERATION_TIMEOUT" check --cluster check "$1" || rc=$?
  # redis-cli can return 1 for open slots alone.
  (( rc == 0 || rc == 1 )) || return 1
  open_slots_signature=$(get_open_slots_signature) || return 1
  [[ $rc == 0 && -z "$open_slots_signature" ]]
}

fix_cluster_slots() {
  run_redis_cli_cluster_op "$CLUSTER_DATA_OPERATION_TIMEOUT" fix --cluster fix "$1" --cluster-yes
}

count_node_slots() {
  awk -v id="$2" '
    { sub(/\r$/, "") }
    $1 == id {
      found = 1
      for (i = 9; i <= NF; i++) {
        if ($i ~ /^\[/) continue
        if ($i ~ /^[0-9]+$/) total++
        else if ($i ~ /^[0-9]+-[0-9]+$/) {
          split($i, range, "-")
          if (range[1] + 0 > range[2] + 0) exit 1
          total += range[2] - range[1] + 1
        } else exit 1
      }
    }
    END { if (!found) exit 1; print total + 0 }
  ' <<< "$1"
}

# check if the cluster has been initialized
check_cluster_initialized() {
  local cluster_pod_fqdn_list="$1"
  if is_empty "$cluster_pod_fqdn_list"; then
    echo "Error: Required environment variable cluster_pod_fqdn_list is not set." >&2
    return 1
  fi

  local service_port
  for pod_fqdn in $(echo "$cluster_pod_fqdn_list" | tr ',' ' '); do
    pod_name=${pod_fqdn%%.*}
    service_port=$(get_pod_service_port_by_network_mode "${pod_name}")
    # A failed query is not evidence that it is safe to create a cluster.
    cluster_info=$(get_cluster_info_with_retry "$pod_fqdn" "$service_port") || return 2
    cluster_state=$(echo "$cluster_info" | awk -F: '/cluster_state/{print $2}' | tr -d '[:space:]')
    [[ "$cluster_state" == ok || "$cluster_state" == fail ]] || return 2
    if equals "$cluster_state" "ok"; then
      echo "FalkorDB Cluster already initialized"
      return 0
    fi
  done
  echo "FalkorDB Cluster not initialized" >&2
  return 1
}

redis_config_get() {
  redis_cli_with_auth -h "$1" -p "$2" config get "$3"
}

build_del_node_command() {
  local available_node="$1"
  local node_to_del_cluster_id="$2"
  local do_forget_node="$3"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    del_node_command="redis-cli $REDIS_CLI_TLS_CMD --cluster del-node $available_node $node_to_del_cluster_id -p $SERVICE_PORT"
    if [[ "$do_forget_node" == "true" ]]; then
      del_node_command="redis-cli $REDIS_CLI_TLS_CMD -p $SERVICE_PORT --cluster call $available_node cluster forget $node_to_del_cluster_id"
    fi
    logging_mask_del_node_command="$del_node_command"
  else
    del_node_command="redis-cli $REDIS_CLI_TLS_CMD --cluster del-node $available_node $node_to_del_cluster_id -p $SERVICE_PORT -a $REDIS_DEFAULT_PASSWORD"
    if [[ "$do_forget_node" == "true" ]]; then
      del_node_command="redis-cli $REDIS_CLI_TLS_CMD -p $SERVICE_PORT --cluster call $available_node cluster forget $node_to_del_cluster_id -a $REDIS_DEFAULT_PASSWORD"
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
  local -a endpoints
  read -r -a endpoints <<< "$1"
  redis_cli_with_auth --cluster create "${endpoints[@]}" --cluster-yes
}

secondary_replicated_to_primary() {
  run_redis_cli_cluster_op "$CLUSTER_OPERATION_TIMEOUT" add-node \
    --cluster add-node "$1" "$2" --cluster-slave --cluster-master-id "$3"
}

scale_out_shard_primary_join_cluster() {
  run_redis_cli_cluster_op "$CLUSTER_OPERATION_TIMEOUT" add-node --cluster add-node "$1" "$2"
}

scale_out_shard_reshard() {
  run_redis_cli_cluster_op "$CLUSTER_DATA_OPERATION_TIMEOUT" reshard \
    --cluster reshard "$1" --cluster-from all --cluster-to "$2" --cluster-slots "$3" --cluster-yes
}

scale_in_shard_rebalance_to_zero() {
  run_redis_cli_cluster_op "$CLUSTER_DATA_OPERATION_TIMEOUT" rebalance \
    --cluster rebalance "$1" --cluster-weight "$2=0" --cluster-yes
}

scale_in_shard_del_node() {
  run_redis_cli_cluster_op "$CLUSTER_OPERATION_TIMEOUT" del-node --cluster del-node "$1" "$2"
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
