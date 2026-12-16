#!/bin/bash

# shellcheck disable=SC2128
# shellcheck disable=SC2207
# shellcheck disable=SC1090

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
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

network_mode="default"

init_environment(){
  if [[ -z "${CURRENT_SHARD_ADVERTISED_PORT}" ]]; then
    CURRENT_SHARD_ADVERTISED_PORT="${CURRENT_SHARD_LB_ADVERTISED_PORT}"
  fi
  if [[ -z "${CURRENT_SHARD_ADVERTISED_BUS_PORT}" ]]; then
    CURRENT_SHARD_ADVERTISED_BUS_PORT="${CURRENT_SHARD_LB_ADVERTISED_BUS_PORT}"
  fi
  if [[ -z "${ALL_SHARDS_ADVERTISED_PORT}" ]]; then
    ALL_SHARDS_ADVERTISED_PORT="${ALL_SHARDS_LB_ADVERTISED_PORT}"
  fi
  if [[ -z "${ALL_SHARDS_ADVERTISED_BUS_PORT}" ]]; then
    ALL_SHARDS_ADVERTISED_BUS_PORT="${ALL_SHARDS_LB_ADVERTISED_BUS_PORT}"
  fi

  # determine cluster network mode
  if [[ -n "$ALL_SHARDS_ADVERTISED_PORT" ]]; then
    network_mode="advertised_svc"
  elif [[ -n "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT" ]]; then
    network_mode="host_network"
  fi
}

load_redis_cluster_common_utils() {
  # the common.sh and redis-cluster-common.sh scripts are defined in the redis-cluster-scripts-template configmap
  # and are mounted to the same path which defined in the cmpd.spec.scripts
  kblib_common_library_file="/scripts/common.sh"
  redis_cluster_common_library_file="/scripts/redis-cluster-common.sh"
  source "${kblib_common_library_file}"
  source "${redis_cluster_common_library_file}"
}

# initialize the other component and pods info
init_other_components_and_pods_info() {
  local current_component="$1"
  local all_pod_ip_list="$2"
  local all_pod_name_list="$3"
  local all_component_list="$4"
  local all_deleting_component_list="$5"
  local all_undeleted_component_list="$6"

  other_components=()
  other_deleting_components=()
  other_undeleted_components=()
  other_undeleted_component_pod_ips=()
  other_undeleted_component_pod_names=()
  other_undeleted_component_nodes=()
  echo "init other components and pods info, current component: $current_component"
  # filter out the components of the given component
  IFS=',' read -ra components <<< "$all_component_list"
  IFS=',' read -ra deleting_components <<< "$all_deleting_component_list"
  IFS=',' read -ra undeleted_components <<< "$all_undeleted_component_list"
  for comp in "${components[@]}"; do
    if contains "$comp" "$current_component"; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_components+=("$comp")
  done
  for comp in "${deleting_components[@]}"; do
    if contains "$comp" "$current_component"; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_deleting_components+=("$comp")
  done
  for comp in "${undeleted_components[@]}"; do
    if contains "$comp" "$current_component"; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_undeleted_components+=("$comp")
  done

  # filter out the pods of the given component
  IFS=',' read -ra pod_ips <<< "$all_pod_ip_list"
  IFS=',' read -ra pod_names <<< "$all_pod_name_list"
  for index in "${!pod_ips[@]}"; do
    if echo "${pod_names[$index]}" | grep "$current_component-"; then
      echo "skip the pod ${pod_names[$index]} as it belongs the component $current_component"
      continue
    fi

    # skip the pod belongs to the deleting component
    for deleting_comp in "${deleting_components[@]}"; do
      if echo "${pod_names[$index]}" | grep "$deleting_comp-"; then
        echo "skip the pod ${pod_names[$index]} as it belongs the deleting component $deleting_comp"
        continue 2
      fi
    done

    other_undeleted_component_pod_ips+=("${pod_ips[$index]}")
    other_undeleted_component_pod_names+=("${pod_names[$index]}")

    local service_port
    service_port=$(get_pod_service_port_by_network_mode "${pod_names[$index]}")

    # TODO: resolve the pod fqdn from the Vars
    pod_name_prefix=$(extract_pod_name_prefix "${pod_names[$index]}")
    pod_fqdn="${pod_names[$index]}.$pod_name_prefix-headless.$CLUSTER_NAMESPACE.svc.$CLUSTER_DOMAIN"
    other_undeleted_component_nodes+=("$pod_fqdn:$service_port")
  done

  echo "other_components: ${other_components[*]}"
  echo "other_deleting_components: ${other_deleting_components[*]}"
  echo "other_undeleted_components: ${other_undeleted_components[*]}"
  echo "other_undeleted_component_pod_ips: ${other_undeleted_component_pod_ips[*]}"
  echo "other_undeleted_component_pod_names: ${other_undeleted_component_pod_names[*]}"
  echo "other_undeleted_component_nodes: ${other_undeleted_component_nodes[*]}"
}

find_exist_available_node() {
  local node_ip
  local node_port
  for node in "${other_undeleted_component_nodes[@]}"; do
    # the $node is the headless address by default, we should get the real node address from cluster nodes
    node_ip=$(echo "$node" | cut -d':' -f1)
    node_port=$(echo "$node" | cut -d':' -f2)
    if check_slots_covered "$node" "$node_port"; then
      # the $node is the headless address by default, we should get the real node address from cluster nodes
      cluster_nodes_info=$(get_cluster_nodes_info "$node_ip" "$node_port")
      status=$?
      if [ $status -ne 0 ]; then
        echo "Failed to get cluster nodes info in find_exist_available_node" >&2
        exit 1
      fi
      # grep my self node and return the nodeIp:port(it may be the announceIp and announcePort, for example when cluster enable NodePort/LoadBalancer service)
      available_node_with_port=$(echo "$cluster_nodes_info" | grep "myself" | awk '{print $2}' | cut -d'@' -f1)
      echo "$available_node_with_port"
      return
    fi
  done
  echo ""
}

fix_unstable_cluster_and_defer() {
  local node_with_port="$1"
  local node_port
  node_port=$(echo "$node_with_port" | cut -d':' -f2)
  if check_slots_covered "$node_with_port" "$node_port"; then
    return 0
  fi

  echo "Redis Cluster is not stable; run cluster fix and defer lifecycle action for retry." >&2
  if fix_cluster_slots "$node_with_port" "$node_port"; then
    echo "Redis Cluster fix completed; defer current lifecycle action so the next retry observes the fixed state." >&2
  else
    echo "Redis Cluster fix failed; defer current lifecycle action for operator-visible retry." >&2
  fi
  return 1
}

extract_pod_name_prefix() {
  local pod_name="$1"
  # shellcheck disable=SC2001
  prefix=$(echo "$pod_name" | sed 's/-[0-9]*$//')
  echo "$prefix"
}

extract_lb_host_by_svc_name() {
  local svc_name="$1"
  for lb_composed_name in $(echo "$ALL_SHARDS_LB_ADVERTISED_HOST" | tr ',' '\n' ); do
    lb_composed_name=${lb_composed_name#*@}
    if [[ ${lb_composed_name} == *":"* ]]; then
       if [[ ${lb_composed_name%:*} == "$svc_name" ]]; then
         echo "${lb_composed_name#*:}"
         break
       fi
    else
       break
    fi
  done
}

# get the current component primary node and other nodes for scale in
get_current_comp_nodes_for_scale_in() {

  parse_node_line_info() {
    local line="$1"

    local node_ip_port_fields
    # 10.42.0.227:6379@16379,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local
    node_ip_port_fields=$(echo "$line" | awk '{print $2}')

    local node_ip_port
    # ip:port without bus port
    node_ip_port=$(echo "$node_ip_port_fields" | awk -F '@' '{print $1}')

    local node_ip
    node_ip=$(echo "$node_ip_port" | cut -d':' -f1)

    local node_port
    node_port=$(echo "$node_ip_port" | cut -d':' -f2)

    local node_fqdn
    # redis-shard-sxj-0.redis-shard-sxj-headless.default.svc
    node_fqdn=$(echo "$line" | awk '{print $2}' | awk -F ',' '{print $2}')

    local node_role
    node_role=$(echo "$line" | awk '{print $3}')

    echo "$node_ip $node_port $node_role $node_fqdn"
  }

  get_node_address_by_network_mode() {
    local node_ip="$1"
    local node_port="$2"
    local node_fqdn="$3"

    case "$network_mode" in
      "advertised_svc")
        echo "$node_ip:$node_port"
        ;;
      "host_network")
        echo "$node_ip:$REDIS_CLUSTER_HOST_NETWORK_PORT"
        ;;
      *)
        # shellcheck disable=SC2153
        echo "$node_fqdn:$SERVICE_PORT"
        ;;
    esac
  }

  categorize_node() {
    local node_address="$1"
    local node_role="$2"
    local belong_current_comp="$3"

    if [[ "$belong_current_comp" == "true" ]]; then
      if [[ "$node_role" =~ "master" && ! "$node_role" =~ "fail" ]]; then
        current_comp_primary_node+=("$node_address")
      else
        current_comp_other_nodes+=("$node_address")
      fi
    fi
  }

  local cluster_node="$1"
  local cluster_node_port="$2"
  cluster_nodes_info=$(get_cluster_nodes_info "$cluster_node" "$cluster_node_port")
  status=$?
  if [ $status -ne 0 ]; then
    echo "Failed to get cluster nodes info in get_current_comp_nodes_for_scale_in" >&2
    return 1
  fi

  current_comp_primary_node=()
  current_comp_other_nodes=()

  # if the cluster_nodes_info contains only one line, it means that the cluster not be initialized
  if [ "$(echo "$cluster_nodes_info" | wc -l)" -eq 1 ]; then
    echo "Cluster nodes info contains only one line, returning..."
    return
  fi

  # prepare CURRENT_SHARD_SVC_LIST for advertised_svc mode
  CURRENT_SHARD_HOST_OR_PORT_LIST=()
  if [ "$network_mode" == "advertised_svc" ]; then
    IFS=',' read -ra CURRENT_POD_LIST <<< "$CURRENT_SHARD_POD_NAME_LIST"
    for pod_name in "${CURRENT_POD_LIST[@]}"; do
      svc_and_port=$(parse_advertised_svc_and_port "$pod_name" "$CURRENT_SHARD_ADVERTISED_PORT" "true")
      svc_name=${svc_and_port%:*}
      lb_host=$(extract_lb_host_by_svc_name "${svc_name}")
      if [ -n "$lb_host" ]; then
          CURRENT_SHARD_HOST_OR_PORT_LIST+=("${lb_host}:6379")
      else
          svc_port="${svc_and_port#*:}"
          CURRENT_SHARD_HOST_OR_PORT_LIST+=(":${svc_port}")
      fi
      echo "pod_name: $pod_name, svc_and_port: $svc_and_port"
    done
    # check length of CURRENT_SHARD_ANNOUNCE_IP_LIST must equal to CURRENT_POD_LIST
    if [ ${#CURRENT_SHARD_HOST_OR_PORT_LIST[@]} -ne ${#CURRENT_POD_LIST[@]} ]; then
      echo "Error: failed to get the pod ip list from KB_POD_LIST"
      return 1
    fi
  fi

  # the output of line is like:
  # 1. using the pod fqdn as the nodeAddr
  # 4958e6dca033cd1b321922508553fab869a29d 10.42.0.227:6379@16379,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287
  # 2. using the nodeport or lb ip as the nodeAddr
  # 4958e6dca033cd1b321922508553fab869a29d 172.10.0.1:31000@31888,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local master master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287
  # 3. using the host network ip as the nodeAddr
  # 4958e6dca033cd1b321922508553fab869a29d 172.10.0.1:1050@1051,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287
  while read -r line; do
    local node_info
    node_info=$(parse_node_line_info "$line")
    read -r node_ip node_port node_role node_fqdn <<< "$node_info"

    belong_current_comp=false
    if [ "$network_mode" == "advertised_svc" ]; then
      for i in "${CURRENT_SHARD_HOST_OR_PORT_LIST[@]}"; do
        node_announce_info=":$node_port"
        if ! is_empty "$CURRENT_SHARD_LB_ADVERTISED_PORT"; then
          node_announce_info="$node_ip:$node_port"
        fi
        if [[ "$i" == "$node_announce_info" ]]; then
          belong_current_comp=true
          break
        fi
      done
    elif [ "$network_mode" == "host_network" ]; then
      if contains "$node_port" "$SERVICE_PORT"; then
        belong_current_comp=true
      fi
    elif contains "$node_fqdn" "$CURRENT_SHARD_COMPONENT_NAME"; then
      belong_current_comp=true
    fi

    local node_address
    node_address=$(get_node_address_by_network_mode "$node_ip" "$node_port" "$node_fqdn")
    categorize_node "$node_address" "$node_role" "$belong_current_comp"
  done <<< "$cluster_nodes_info"

  echo "current_comp_primary_node: ${current_comp_primary_node[*]}"
  echo "current_comp_other_nodes: ${current_comp_other_nodes[*]}"
}

get_pod_announce_endpoint() {
  resolve_pod_announce_endpoint "$1" fqdn
}

join_redis_cluster_as_new_shard() {
  local anchor="$1" pod fqdn port address
  if [[ -z "$anchor" ]] || (( cur_count == 0 || cur_fresh != cur_count )); then
    cluster_decision 2 wait local_pods_or_anchor_not_ready
    return 1
  fi
  if ! current_shard_absent_from_anchor; then
    cluster_decision 2 wait anchor_already_knows_shard
    return 1
  fi
  read -r pod fqdn port <<< "$cur_endpoints"
  if ! address=$(get_pod_announce_endpoint "$fqdn"); then
    cluster_decision 2 wait missing_primary_address
    return 1
  fi
  # The ACL helper changes shell options and may call exit on failure.
  if ! ( sync_acl_for_redis_cluster_shard ); then
    cluster_decision 2 wait acl_failed
    return 1
  fi
  cluster_decision 2 join "primary=$pod anchor=$anchor"
  if ! scale_out_shard_primary_join_cluster "$address" "$anchor"; then
    cluster_decision 2 wait join_failed
  fi
  return 1
}

scale_out_redis_cluster_shard() {
  local host="$cur_master_view_host" port="$cur_master_view_port"
  local selection donor surplus n line
  local -A v
  if ! is_my_reshard_turn "$CURRENT_SHARD_COMPONENT_SHORT_NAME" "$threshold"; then
    cluster_decision 1 wait queued
    return 1
  fi
  if ! cluster_check_stable "$host" "$port"; then
    cluster_decision 1 wait unstable_cluster >&2
    return 1
  fi
  if ! selection=$(pick_reshard_donor "$host" "$port" "$target" "$cur_master_id"); then
    cluster_decision 1 wait no_surplus_donor
    return 1
  fi
  read -r donor surplus <<< "$selection"
  n=$((threshold - cur_master_slots))
  if (( surplus < n )); then n=$surplus; fi
  cluster_decision 1 reshard "donor=$donor slots=$n"
  if ! scale_out_shard_reshard "$cur_master_announce" "$cur_master_id" "$n" "$donor"; then
    cluster_decision 1 wait reshard_failed
    return 1
  fi
  if ! line=$(probe_cluster_node "$host" "$port"); then
    cluster_decision 1 wait refresh_failed
    return 1
  fi
  read_node_view "$line" v
  if [[ ${v[id]} != "$cur_master_id" || ${v[role]} != master || $(classify_node_view "$line") != healthy ||
        ${v[imp]} != 0 || ${v[mig]} != 0 || ${v[slots]} -lt "$threshold" ]]; then
    cluster_decision 1 wait "state=${v[state]} slots=${v[slots]} imp=${v[imp]} mig=${v[mig]}"
    return 1
  fi
  # A donor can still be migrating even when the receiver has no open slots.
  if ! cluster_check_stable "$host" "$port"; then
    cluster_decision 1 wait unstable_after_reshard >&2
    return 1
  fi
  cluster_decision 1 "done" reshard_complete
  return 0
}

sync_acl_for_redis_cluster_shard() {
  echo "Sync ACL rules for redis cluster shard..."
  set +ex
  redis_base_cmd="redis-cli $REDIS_CLI_TLS_CMD -a $REDIS_DEFAULT_PASSWORD"
  if [ -z "$REDIS_DEFAULT_PASSWORD" ]; then
     redis_base_cmd="redis-cli $REDIS_CLI_TLS_CMD"
  fi
  is_ok=false
  acl_list=""
  # 1. get acl list from other pods
  local -a pod_fqdns
  IFS=, read -ra pod_fqdns <<< "${post_provision_fqdns-$(get_all_shards_pod_fqdns)}"
  for pod_fqdn in "${pod_fqdns[@]}"; do
    pod_name=${pod_fqdn%%.*}
    pod_service_port=$(get_post_provision_service_port "$pod_name") || continue
    [[ "$pod_service_port" =~ ^[1-9][0-9]*$ ]] || continue
    cluster_info=$(get_cluster_info_with_retry "$pod_fqdn" "$pod_service_port")
    status=$?
    if [ $status -ne 0 ]; then
      continue
    fi
    cluster_state=$(echo "$cluster_info" | awk -F: '/cluster_state/{print $2}' | tr -d '[:space:]')
    if is_empty "$cluster_state" || equals "$cluster_state" "ok"; then
       acl_list=$($redis_base_cmd -p $pod_service_port -h "$pod_fqdn" ACL LIST)
       is_ok=true
       break
    fi
  done

  if [ "$is_ok" = false ]; then
      echo "Failed to get ACL LIST from other shard pods" >&2
      exit 1
  fi

  if [ -z "$acl_list" ]; then
      echo "No ACL rules found in other pods, skip synchronization" >&2
      return
  fi
  # 2. apply acl list to current shard pods
  set -e
  while IFS= read -r user_rule; do
      [[ -z "$user_rule" ]] && continue

      if [[ "$user_rule" =~ ^user[[:space:]]+([^[:space:]]+) ]]; then
          username="${BASH_REMATCH[1]}"
      else
        # skip invalid user rule
        continue
      fi

      if [[ "$username" == "default" ]]; then
          continue
      fi
      rule_part="${user_rule#user $username }"
      for pod_fqdn in $(echo "$CURRENT_SHARD_POD_FQDN_LIST" | tr ',' '\n'); do
         $redis_base_cmd -h $pod_fqdn -p $SERVICE_PORT ACL SETUSER "$username" $rule_part >&2
         $redis_base_cmd -h $pod_fqdn -p $SERVICE_PORT ACL save >&2
      done
  done <<< "$acl_list"
  set_xtrace_when_ut_mode_false
}

# The legacy scale-in repair list is separate from other_undeleted_component_nodes.
declare -ga other_component_nodes
scale_in_redis_cluster_shard() {
  # check KB_CLUSTER_COMPONENT_IS_SCALING_IN env
  if is_empty "$KB_CLUSTER_COMPONENT_IS_SCALING_IN"; then
    echo "The KB_CLUSTER_COMPONENT_IS_SCALING_IN env is not set, skip scaling in"
    return 0
  fi

  if is_empty "$CURRENT_SHARD_COMPONENT_SHORT_NAME" || is_empty "$KB_CLUSTER_POD_NAME_LIST" || is_empty "$KB_CLUSTER_POD_HOST_IP_LIST" || is_empty "$KB_CLUSTER_COMPONENT_POD_NAME_LIST" || is_empty "$KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST"; then
    echo "Error: Required environment variable CURRENT_SHARD_COMPONENT_SHORT_NAME, KB_CLUSTER_POD_NAME_LIST, KB_CLUSTER_POD_HOST_IP_LIST, KB_CLUSTER_COMPONENT_POD_NAME_LIST and KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST are not set when scale in redis cluster shard" >&2
    return 1
  fi
  # Forget fail node when cluster is ok
  # forget_fail_node_when_cluster_is_ok "127.0.0.1" "$SERVICE_PORT"
  # init information for the other components and pods
  init_other_components_and_pods_info "$CURRENT_SHARD_COMPONENT_SHORT_NAME" "$KB_CLUSTER_POD_IP_LIST" "$KB_CLUSTER_POD_NAME_LIST" "$KB_CLUSTER_COMPONENT_LIST" "$KB_CLUSTER_COMPONENT_DELETING_LIST" "$KB_CLUSTER_COMPONENT_UNDELETED_LIST"
  if [ ${#other_component_nodes[@]} -gt 0 ]; then
    fix_unstable_cluster_and_defer "${other_component_nodes[0]}" || return 1
  fi
  available_node=$(find_exist_available_node)
  if is_empty "$available_node"; then
    echo "No stable available Redis Cluster node found before scaling in shard" >&2
    return 1
  fi
  available_node_fqdn=$(echo "$available_node" | awk -F ':' '{print $1}')
  available_node_port=$(echo "$available_node" | awk -F ':' '{print $2}')
  get_current_comp_nodes_for_scale_in "$available_node_fqdn" "$available_node_port"

  # Check if the number of shards in the cluster is less than 3 after scaling down.
  current_comp_pod_count=0
  for pod_name in $(echo "$KB_CLUSTER_COMPONENT_POD_NAME_LIST" | tr ',' ' '); do
    if [[ "$pod_name" == "$CURRENT_SHARD_COMPONENT_NAME"* ]]; then
      current_comp_pod_count=$((current_comp_pod_count + 1))
    fi
  done
  shard_count=$((${#other_undeleted_component_nodes[@]} / current_comp_pod_count))
  if [ $shard_count -lt 3 ]; then
    echo "The number of shards in the cluster is less than 3 after scaling in, please check." >&2
    return 1
  fi

  # set the current shard component slot to 0 by rebalance command
  for primary_node in "${current_comp_primary_node[@]}"; do
    primary_node_fqdn=$(echo "$primary_node" | awk -F ':' '{print $1}')
    primary_node_port=$(echo "$primary_node" | awk -F ':' '{print $2}')
    primary_node_cluster_id=$(get_cluster_id "$primary_node_fqdn" "$primary_node_port")
    if scale_in_shard_rebalance_to_zero "$primary_node" "$primary_node_cluster_id"; then
      echo "Redis cluster scale in shard rebalance to zero successfully"
    else
      echo "Failed to rebalance the cluster for the current component when scaling in" >&2
      return 1
    fi
  done

  sleep_when_ut_mode_false 5

  # delete the current shard component nodes from the cluster
  for node_to_del in "${current_comp_primary_node[@]}" "${current_comp_other_nodes[@]}"; do
    node_to_del_fqdn=$(echo "$node_to_del" | awk -F ':' '{print $1}')
    node_to_del_port=$(echo "$node_to_del" | awk -F ':' '{print $2}')
    node_to_del_cluster_id=$(get_cluster_id "$node_to_del_fqdn" "$node_to_del_port")
    if scale_in_shard_del_node "$available_node" "$node_to_del_cluster_id"; then
      echo "Redis cluster scale in shard delete node $node_to_del successfully"
    else
      echo "Failed to delete the node $node_to_del from the cluster when scaling in" >&2
      return 1
    fi
  done
  return 0
}

initialize_or_scale_out_redis_cluster() {
  local -a shards=()
  local leader target threshold g_anchor_announce post_provision_fqdns
  local cur_endpoints cur_fresh cur_unknown cur_count
  local cur_master_pod cur_master_id cur_master_slots cur_master_imp cur_master_mig
  local cur_master_view_host cur_master_view_port cur_master_announce
  prepare_cluster_round || return 1

  # 1. Resume a joined shard. Inspect all pods before making any changes.
  inspect_current_shard || return 1
  if [[ -n "$cur_master_pod" ]]; then
    if ! ensure_current_shard_replicas "$cur_master_announce" "$cur_master_id"; then
      cluster_decision 1 wait replicas_not_ready
      return 1
    fi
    if (( cur_master_slots < threshold )); then
      scale_out_redis_cluster_shard || return 1
      return 0
    fi
    if ! cluster_check_stable "$cur_master_view_host" "$cur_master_view_port"; then
      cluster_decision 1 wait unstable_cluster >&2
      return 1
    fi
    cluster_decision 1 "done" shard_ready
    return 0
  fi

  # 2. Only fresh/unknown shards get here. Keep the scan in this shell so
  # step 3 can distinguish an empty cluster from a failed or partial probe.
  if find_healthy_anchor "$CURRENT_SHARD_COMPONENT_SHORT_NAME" >/dev/null; then
    join_redis_cluster_as_new_shard "$g_anchor_announce"
    return 1
  fi

  # 3. Only the elected shard may create, and only if every pod was fresh.
  bootstrap_redis_cluster_as_leader
  return 1
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
if [ $# -eq 1 ]; then
  load_redis_cluster_common_utils
  init_environment
  case $1 in
  --help)
    echo "Usage: $0 [options]"
    echo "Options:"
    echo "  --help                show help information"
    echo "  --post-provision      initialize or scale out Redis Cluster Shard"
    echo "  --pre-terminate       stop or scale in Redis Cluster Shard"
    exit 0
    ;;
  --post-provision)
    if initialize_or_scale_out_redis_cluster; then
      echo "Redis Cluster initialized or scale out shard successfully"
    else
      echo "Failed to initialize or scale out Redis Cluster shard" >&2
      exit 1
    fi
    exit 0
    ;;
  --pre-terminate)
    if scale_in_redis_cluster_shard; then
      echo "Redis Cluster scale in shard successfully"
    else
      echo "Failed to scale in Redis Cluster shard" >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    echo "Error: invalid option '$1'"
    exit 1
    ;;
  esac
fi
