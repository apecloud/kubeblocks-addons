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
  output=$($check_ready_cmd)
  set_xtrace_when_ut_mode_false
  status=$?
  if [ $status -ne 0 ] || [ "$output" != "PONG" ] ; then
    echo "Failed to execute the check ready command: $check_ready_cmd" >&2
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

# Limit authentication to this invocation, including when the caller traces commands.
redis_cli_with_auth() (
  set +x
  local -a tls_args
  read -ra tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  if [[ -n ${REDIS_DEFAULT_PASSWORD:-} ]]; then
    export REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
  else
    unset REDISCLI_AUTH
  fi
  redis-cli "${tls_args[@]}" "$@"
)

get_cluster_info() {
  redis_cli_with_auth -h "$1" -p "$2" cluster info 2>/dev/null
}

get_cluster_nodes_info() {
  redis_cli_with_auth -h "$1" -p "$2" cluster nodes 2>/dev/null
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

# A nonzero check may report open slots AND complete coverage. Only the
# open-slot diagnostics are repairable. Never print the raw CLI output.
get_open_slots_signature() (
  set +x
  local check lines rc=0
  check=$(redis_cli_with_auth --cluster check "$1" 2>&1) || rc=$?
  (( rc == 0 || rc == 1 )) || return 1
  lines=$(awk '
    /\[OK\] All nodes agree about slots configuration/ { agree = 1 }
    /\[OK\] All 16384 slots covered/ { covered = 1 }
    /\[ERR\]|NOAUTH|WRONGPASS|Could not connect|replied with error|[Ee]rror:([^0-9]|[[:xdigit:]]+:|$)/ { bad = 1 }
    /[Cc]onnection (refused|closed|timed out)|SSL_connect failed|TLS handshake failed|certificate verify failed/ { bad = 1 }
    /The following slots are open:|has slots in (importing|migrating) state/ { print; next }
    /\[WARNING\]/ { bad = 1 }
    END { if (bad || !agree || !covered) exit 1 }
  ' <<< "$check") || return 1
  if [[ -n "$lines" ]]; then
    LC_ALL=C sort <<< "$lines"
  else
    return "$rc"
  fi
)

check_slots_stable() {
  open_slots_signature=$(get_open_slots_signature "$1") || return 1
  [[ -z "$open_slots_signature" ]]
}

check_slots_covered() {
  check_slots_stable "$1"
}

fix_cluster_slots() {
  redis_cli_with_auth --cluster fix "$1" --cluster-yes </dev/null >/dev/null 2>&1
}

count_node_slots() {
  parse_node_slots "$1" "$2"
}

select_reshard_source() {
  parse_node_slots "$1" "$2" "$3"
}

# Without a target, count the given node. With a target, compare other masters.
parse_node_slots() {
  awk -v id="$2" -v target="${3:-}" '
    function slot_count(    i, range, total) {
      for (i = 9; i <= NF; i++) {
        if ($i ~ /^\[[0-9]+-(<|>)-[[:alnum:]]+\]$/) continue
        if ($i ~ /^[0-9]+$/ && $i + 0 < 16384) total++
        else if ($i ~ /^[0-9]+-[0-9]+$/) {
          split($i, range, "-")
          if (range[1] + 0 > range[2] + 0 || range[2] + 0 >= 16384) return -1
          total += range[2] - range[1] + 1
        } else return -1
      }
      return total + 0
    }
    { sub(/\r$/, "") }
    target == "" {
      if ($1 == id && NF >= 8) {
        count = slot_count()
        if (count >= 0) result = count
        exit
      }
      next
    }
    $1 != id {
      flags = "," $3 ","
      if ($8 != "connected" || flags !~ /,master,/ || flags ~ /,(fail|fail\?|noaddr|handshake),/) next
      count = slot_count()
      if (count < 0) { bad = 1; exit }
      if (count - target > surplus) {
        surplus = count - target
        result = $1 " " surplus
      }
    }
    END { if (bad || result == "") exit 1; print result }
  ' <<< "$1"
}

# Distinguish a fresh standalone node (1) from an inconclusive probe (2).
# A cluster in fail state may just need its open slots repaired.
probe_cluster_node() {
  local info state known assigned
  info=$(get_cluster_info "$1" "$2") || return 2
  read -r state known assigned < <(awk -F: '
    { sub(/\r$/, "") }
    $1 == "cluster_state" { state = $2 }
    $1 == "cluster_known_nodes" { known = $2 }
    $1 == "cluster_slots_assigned" { assigned = $2 }
    END { print state, known, assigned }
  ' <<< "$info")
  [[ "$state" == ok || "$state" == fail ]] || return 2
  [[ "$known" =~ ^[0-9]+$ && "$assigned" =~ ^[0-9]+$ ]] || return 2
  if (( known > 1 && assigned > 0 )); then
    echo "$state $assigned"
    return 0
  fi
  [[ "$state" == fail && "$known" == 1 && "$assigned" == 0 ]] || return 2
  return 1
}

check_cluster_initialized() {
  local fqdn port result=1
  local -a pods
  IFS=',' read -ra pods <<< "$1"
  (( ${#pods[@]} > 0 )) || return 2
  for fqdn in "${pods[@]}"; do
    port=$(get_pod_service_port_by_network_mode "${fqdn%%.*}") || return 2
    if probe_cluster_node "$fqdn" "$port" >/dev/null; then
      return 0
    elif [[ $? != 1 ]]; then
      result=2
    fi
  done
  return "$result"
}

redis_config_get() (
  set +x
  local REDIS_DEFAULT_PASSWORD="$3"
  local -a command
  read -ra command <<< "$4"
  redis_cli_with_auth -h "$1" -p "$2" "${command[@]}" 2>/dev/null
)

# Turn off tracing before expanding the password at the four-argument call site.
get_config_announce_ip() (
  set +x
  local reply
  reply=$(redis_config_get "$1" "$2" "$REDIS_DEFAULT_PASSWORD" "config get cluster-announce-ip") || return 1
  sed -n '2p' <<< "$reply"
)

build_redis_cluster_create_command() {
  local primary_nodes="$1"
  unset_xtrace_when_ut_mode_false
  if is_empty "$REDIS_DEFAULT_PASSWORD"; then
    initialize_command="redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes --cluster-yes"
    logging_mask_initialize_command="$initialize_command"
  else
    initialize_command="redis-cli $REDIS_CLI_TLS_CMD --cluster create $primary_nodes -a $REDIS_DEFAULT_PASSWORD --cluster-yes"
    logging_mask_initialize_command="${initialize_command/$REDIS_DEFAULT_PASSWORD/********}"
  fi
  echo "initialize cluster command: $logging_mask_initialize_command" >&2
  set_xtrace_when_ut_mode_false
  echo "$initialize_command"
}

create_redis_cluster() {
  local primary_nodes="$1"
  initialize_command=$(build_redis_cluster_create_command "$primary_nodes")
  if ! $initialize_command; then
    echo "Failed to create FalkorDB Cluster" >&2
    return 1
  fi
  return 0
}

secondary_replicated_to_primary() {
  redis_cli_with_auth --cluster add-node "$1" "$2" --cluster-slave --cluster-master-id "$3" >/dev/null 2>&1
}

scale_out_shard_primary_join_cluster() {
  redis_cli_with_auth --cluster add-node "$1" "$2" >/dev/null 2>&1
}

scale_out_shard_reshard() {
  redis_cli_with_auth --cluster reshard "$1" --cluster-from "${4:-all}" --cluster-to "$2" \
    --cluster-slots "$3" --cluster-yes >/dev/null 2>&1
}

scale_in_shard_rebalance_to_zero() {
  redis_cli_with_auth --cluster rebalance "$1" --cluster-weight "$2=0" --cluster-yes >/dev/null 2>&1
}

scale_in_shard_del_node() {
  redis_cli_with_auth --cluster del-node "$1" "$2" >/dev/null 2>&1
}

cli_timeout=${cli_timeout:-3}

budget_now() {
  echo "$SECONDS"
}

# Only transport failures (rc=1) may be treated as an unreachable node.
check_budget() {
  local cost=${1:-$cli_timeout}
  if [[ -n ${action_deadline:-} ]] && (( $(budget_now) + cost > action_deadline )); then
    echo "action budget exhausted" >&2
    return 3
  fi
}

budget_sleep() {
  check_budget "$1" || return 3
  sleep_when_ut_mode_false "$1"
}

# Keep stderr separate. redis-cli can exit successfully on a RESP error.
falkordb_cluster_cli() {
  local host=$1 port=$2 reply first
  local -a tls_args
  check_budget || return 3
  shift 2
  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  set -- redis-cli "${tls_args[@]}" --raw --no-auth-warning -h "$host" -p "$port" "$@"
  if [[ -n ${REDIS_DEFAULT_PASSWORD:-} ]]; then
    reply=$(REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD" timeout "$cli_timeout" "$@") || return 1
  else
    reply=$(unset REDISCLI_AUTH; timeout "$cli_timeout" "$@") || return 1
  fi
  reply=${reply//$'\r'/}
  [[ -z $reply ]] || printf '%s\n' "$reply"
  first=${reply%%$'\n'*}
  if [[ $first != OK && $first =~ ^[A-Z][A-Z_]+(\ |$) ]]; then
    return 2
  fi
  return 0
}
