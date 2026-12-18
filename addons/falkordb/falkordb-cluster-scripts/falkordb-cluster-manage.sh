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

# declare the global variables for initialize redis cluster
declare -gA initialize_redis_cluster_primary_nodes
declare -gA initialize_redis_cluster_secondary_nodes
declare -gA initialize_pod_name_to_advertise_host_port_map

# declare the global variables for scale out redis cluster shard
declare -gA scale_out_shard_default_primary_node
declare -gA scale_out_shard_default_other_nodes
network_mode="default"

component_list_contains_exact() {
  local component_list="$1"
  local component="$2"

  if [[ -z "$component_list" || -z "$component" ]]; then
    return 1
  fi

  IFS=',' read -ra components <<< "$component_list"
  for item in "${components[@]}"; do
    if [[ "$item" == "$component" ]]; then
      return 0
    fi
  done
  return 1
}

component_matches_shard_name() {
  local shard_name="$1"
  local component_name="$2"
  local component_short_name="$3"

  if [[ -z "$shard_name" || -z "$component_name" ]]; then
    return 1
  fi
  if [[ "$shard_name" == "$component_name" ]]; then
    return 0
  fi
  if [[ -n "$component_short_name" && "$shard_name" == "$component_short_name" ]]; then
    return 0
  fi
  if [[ "$component_name" == *-"$shard_name" ]]; then
    return 0
  fi
  return 1
}

component_list_without_exact() {
  local component_list="$1"
  local component="$2"
  local result=""

  if [[ -z "$component_list" || -z "$component" ]]; then
    return 0
  fi

  IFS=',' read -ra components <<< "$component_list"
  for item in "${components[@]}"; do
    if [[ -z "$item" || "$item" == "$component" ]]; then
      continue
    fi
    if [[ -z "$result" ]]; then
      result="$item"
    else
      result="$result,$item"
    fi
  done
  echo "$result"
}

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

  if [[ -n "$ALL_SHARDS_ADVERTISED_PORT" ]]; then
    network_mode="advertised_svc"
  elif [[ -n "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT" ]]; then
    network_mode="host_network"
  fi

  ALL_SHARDS_POD_NAME_LIST_COMBINED=$(get_all_shards_pods 2>/dev/null || true)
  ALL_SHARDS_POD_FQDN_LIST_COMBINED=$(get_all_shards_pod_fqdns 2>/dev/null || true)
  ALL_SHARDS_COMPONENT_LIST=$(get_all_shards_components 2>/dev/null || true)
  ALL_SHARDS_UNDELETED_COMPONENT_LIST="${ALL_SHARDS_UNDELETED_COMPONENT_LIST:-$ALL_SHARDS_COMPONENT_LIST}"
  ALL_SHARDS_DELETING_COMPONENT_LIST="${ALL_SHARDS_DELETING_COMPONENT_LIST:-}"
  CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="${CURRENT_SHARD_POD_NAME_LIST:-}"
  CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="${CURRENT_SHARD_POD_FQDN_LIST:-}"

  if component_matches_shard_name "${KB_REMOVE_SHARD_NAME:-}" "${CURRENT_SHARD_COMPONENT_NAME:-}" "${CURRENT_SHARD_COMPONENT_SHORT_NAME:-}"; then
    ALL_SHARDS_DELETING_COMPONENT_LIST="${ALL_SHARDS_DELETING_COMPONENT_LIST:-$CURRENT_SHARD_COMPONENT_SHORT_NAME}"
    if component_list_contains_exact "$ALL_SHARDS_UNDELETED_COMPONENT_LIST" "$CURRENT_SHARD_COMPONENT_SHORT_NAME"; then
      ALL_SHARDS_UNDELETED_COMPONENT_LIST=$(component_list_without_exact "$ALL_SHARDS_UNDELETED_COMPONENT_LIST" "$CURRENT_SHARD_COMPONENT_SHORT_NAME")
    fi
    echo "Detected shardRemove context from KB_REMOVE_SHARD_NAME"
  fi

  export ALL_SHARDS_POD_NAME_LIST_COMBINED
  export ALL_SHARDS_POD_FQDN_LIST_COMBINED
  export ALL_SHARDS_COMPONENT_LIST
  export ALL_SHARDS_UNDELETED_COMPONENT_LIST
  export ALL_SHARDS_DELETING_COMPONENT_LIST
  export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
  export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
  export network_mode
}

load_redis_cluster_common_utils() {
  # the common.sh and falkordb-cluster-common.sh scripts are defined in the falkordb-cluster-scripts-template configmap
  # and are mounted to the same path which defined in the cmpd.spec.scripts
  kblib_common_library_file="/scripts/common.sh"
  redis_cluster_common_library_file="/scripts/falkordb-cluster-common.sh"
  source "${kblib_common_library_file}"
  source "${redis_cluster_common_library_file}"
}

check_initialize_nodes_ready() {
  local nodes=("$@")
  for node in "${nodes[@]}"; do
    local host port
    host=$(echo "$node" | cut -d':' -f1)
    port=$(echo "$node" | cut -d':' -f2)
    if ! check_redis_server_ready_with_retry "$host" "$port"; then
      return 1
    fi
  done
  return 0
}

# initialize the other component and pods info
init_other_components_and_pods_info() {
  local current_component="$1"
  local all_pod_fqdn_list="$2"
  local all_component_list="$3"
  local all_deleting_component_list="$4"
  local all_undeleted_component_list="$5"

  other_components=()
  other_deleting_components=()
  other_undeleted_components=()
  other_undeleted_component_pod_names=()
  other_undeleted_component_nodes=()
  echo "init other components and pods info, current component: $current_component"
  # filter out the components of the given component
  IFS=',' read -ra components <<< "$all_component_list"
  IFS=',' read -ra deleting_components <<< "$all_deleting_component_list"
  IFS=',' read -ra undeleted_components <<< "$all_undeleted_component_list"
  for comp in "${components[@]}"; do
    if [[ "$comp" == "$current_component" ]]; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_components+=("$comp")
  done
  for comp in "${deleting_components[@]}"; do
    if [[ "$comp" == "$current_component" ]]; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_deleting_components+=("$comp")
  done
  for comp in "${undeleted_components[@]}"; do
    if [[ "$comp" == "$current_component" ]]; then
      echo "skip the component $comp as it is the current component"
      continue
    fi
    other_undeleted_components+=("$comp")
  done

  # filter out the pods of the given component
  for pod_fqdn in $(echo "$all_pod_fqdn_list" | tr ',' '\n'); do
    pod_name=${pod_fqdn%%.*}
    if echo "$pod_name" | grep "$current_component-"; then
      echo "skip the pod $pod_name as it belongs the component $current_component"
      continue
    fi

    # skip the pod belongs to the deleting component
    for deleting_comp in "${deleting_components[@]}"; do
      if echo "$pod_name" | grep "$deleting_comp-"; then
        echo "skip the pod $pod_name as it belongs the deleting component $deleting_comp"
        continue 2
      fi
    done

    other_undeleted_component_pod_names+=("$pod_name")

    local service_port
    service_port=$(get_pod_service_port_by_network_mode "$pod_name")

    other_undeleted_component_nodes+=("$pod_fqdn:$service_port")
  done

  echo "other_components: ${other_components[*]}"
  echo "other_deleting_components: ${other_deleting_components[*]}"
  echo "other_undeleted_components: ${other_undeleted_components[*]}"
  echo "other_undeleted_component_pod_names: ${other_undeleted_component_pod_names[*]}"
  echo "other_undeleted_component_nodes: ${other_undeleted_component_nodes[*]}"
}

# Prefer a healthy seed, but keep a reachable, initialized cluster eligible
# for repair even when --cluster check would reject open slots.
find_exist_available_node() {
  local node info state known assigned nodes address best="" best_assigned=0
  for node in "${other_undeleted_component_nodes[@]}"; do
    info=$(get_cluster_info "${node%:*}" "${node##*:}") || continue
    read -r state known assigned < <(awk -F: '
      { sub(/\r$/, "") }
      $1 == "cluster_state" { state = $2 }
      $1 == "cluster_known_nodes" { known = $2 }
      $1 == "cluster_slots_assigned" { assigned = $2 }
      END { print state, known, assigned }
    ' <<< "$info")
    [[ "$state" == ok || "$state" == fail ]] || continue
    [[ "$known" =~ ^[0-9]+$ && "$assigned" =~ ^[0-9]+$ ]] || continue
    (( known > 1 && assigned > 0 )) || continue
    nodes=$(get_cluster_nodes_info "${node%:*}" "${node##*:}") || continue
    address=$(awk '("," $3 ",") ~ /,myself,/ { split($2, addr, "@"); print addr[1]; exit }' <<< "$nodes")
    [[ "$address" =~ ^.+:[0-9]+$ ]] || continue
    if [[ "$state" == ok ]]; then
      echo "$address"
      return 0
    fi
    if (( assigned > best_assigned )); then
      best=$address
      best_assigned=$assigned
    fi
  done
  [[ -n "$best" ]] || return 1
  echo "$best"
}

ensure_cluster_slots_stable() {
  local node="$1" open_slots_signature first_signature
  check_slots_stable "$node" && return 0
  first_signature=$open_slots_signature
  [[ -n "$first_signature" ]] || return 1

  sleep_when_ut_mode_false "$SLOT_FIX_QUIESCE_SECONDS" || return 1
  check_slots_stable "$node" && return 0
  [[ "$open_slots_signature" == "$first_signature" ]] || return 1
  fix_cluster_slots "$node" || return 1
  check_slots_stable "$node"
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

# Never treat a failed or incomplete CLUSTER NODES read as an empty shard.
# All network modes announce the pod FQDN after the bus port.
get_scaling_nodes() {
  local nodes
  nodes=$(get_cluster_nodes_info "${1%:*}" "${1##*:}") || return 1
  awk '
    { sub(/\r$/, "") }
    NF {
      split($2, addr, ",")
      if (NF < 8 || !addr[2] || $8 != "connected" || seen[$1]++) exit 1
      if (("," $3 ",") ~ /,myself,/) self++
      count++
      print
    }
    END { if (self != 1 || count < 2) exit 1 }
  ' <<< "$nodes"
}

get_current_shard_master_id() {
  awk -v prefix="$CURRENT_SHARD_COMPONENT_NAME-" '
    {
      split($2, addr, ",")
      flags = "," $3 ","
      if (index(addr[2], prefix) == 1 && flags ~ /,master,/ && flags !~ /,fail\?,|,fail,/) {
        master = $1
        count++
      }
    }
    END {
      if (count > 1) exit 1
      if (count == 1) print master
    }
  ' <<< "$1"
}

get_configured_announce_ip() {
  local response
  response=$(redis_config_get "$1" "$2" cluster-announce-ip) || return 1
  sed -n '2p' <<< "$response"
}

# init the current shard component default primary and secondary nodes for scale out shard.
# TODO: if advertised address is enable and instanceTemplate is specified, the pod service could not be parsed from the pod ordinal.
init_current_comp_default_nodes_for_scale_out() {
  scale_out_shard_default_primary_node=()
  scale_out_shard_default_other_nodes=()
  if is_empty "$CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE" || is_empty "$CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE"; then
    echo "Error: Required environment variable CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE and CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE are not set when initializing current shard default nodes" >&2
    return 1
  fi

  # categorize the scale out node map
  categorize_scale_out_node_map() {
    local pod_name="$1"
    local node_address="$2"
    local pod_ordinal="$3"

    if equals "$pod_ordinal" "$min_lexicographical_pod_ordinal"; then
      scale_out_shard_default_primary_node["$pod_name"]="$node_address"
    else
      scale_out_shard_default_other_nodes["$pod_name"]="$node_address"
    fi
  }

  # handle the advertised service network mode (currently only support NodePort service type
  handle_advertised_svc_network_mode() {
    local pod_fqdn="$1"
    local pod_name_ordinal="$2"
    local pod_name=${pod_fqdn%%.*}

    local pod_host_ip
    local pod_service_port
    pod_service_port=$(get_pod_service_port_by_network_mode "$pod_name") || {
      echo "Failed to get service port for pod: $pod_name" >&2
      return 1
    }
    pod_host_ip=$(get_configured_announce_ip "$pod_fqdn" "$pod_service_port")
    if is_empty "$pod_host_ip"; then
      echo "Failed to get host ip of pod $pod_name" >&2
      return 1
    fi

    local old_ifs="$IFS"
    IFS=','
    set -f
    read -ra advertised_infos <<< "$CURRENT_SHARD_ADVERTISED_PORT"
    set +f
    IFS="$old_ifs"

    local found_advertised_port=false
    for advertised_info in "${advertised_infos[@]}"; do
      local advertised_svc advertised_port advertised_svc_ordinal
      advertised_svc=$(echo "$advertised_info" | cut -d':' -f1)
      advertised_port=$(echo "$advertised_info" | cut -d':' -f2)
      advertised_svc_ordinal=$(extract_obj_ordinal "$advertised_svc")

      if [ "$pod_name_ordinal" == "$advertised_svc_ordinal" ]; then
        lb_host=$(extract_lb_host_by_svc_name "${advertised_svc}")
        if ! is_empty "$lb_host"; then
            echo "Found load balancer host for svcName '$advertised_svc', value is '$lb_host'."
            pod_host_ip="$lb_host"
            advertised_port="6379"
        fi
        status=$?
        if is_empty "$pod_host_ip" || [ $status -ne 0 ]; then
          echo "Failed to get host ip of pod $pod_name" >&2
          return 1
        fi

        categorize_scale_out_node_map "$pod_name" "$pod_host_ip:$advertised_port" "$pod_name_ordinal"
        found_advertised_port=true
        break
      fi
    done

    if [ "$found_advertised_port" = false ]; then
      echo "Advertised port not found for pod $pod_name" >&2
      return 1
    fi
    return 0
  }

  # handle the host network mode
  handle_host_network_mode() {
    local pod_fqdn="$1"
    local pod_name_ordinal="$2"
    local pod_name=${pod_fqdn%%.*}

    local pod_host_ip
    local pod_service_port
    pod_service_port=$(get_pod_service_port_by_network_mode "$pod_name") || {
      echo "Failed to get service port for pod: $pod_name" >&2
      return 1
    }
    pod_host_ip=$(get_configured_announce_ip "$pod_fqdn" "$pod_service_port")
    if is_empty "$pod_host_ip"; then
      echo "Failed to get host ip of pod $pod_name in host network mode" >&2
      return 1
    fi

    categorize_scale_out_node_map "$pod_name" "$pod_host_ip:$REDIS_CLUSTER_HOST_NETWORK_PORT" "$pod_name_ordinal"
    return 0
  }

  # handle the default network mode
  handle_default_network_mode() {
    local pod_fqdn="$1"
    local pod_name_ordinal="$2"
    local pod_name=${pod_fqdn%%.*}

    local port="$SERVICE_PORT"

    if is_empty "$pod_fqdn"; then
      echo "Error: Failed to get pod $pod_name fqdn from current shard pod FQDN list" >&2
      return 1
    fi

    categorize_scale_out_node_map "$pod_name" "$pod_fqdn:$port" "$pod_name_ordinal"
    return 0
  }

  process_pod_by_network_mode() {
    local network_mode="$1"
    local pod_fqdn="$2"
    local pod_name_ordinal="$3"

    case "$network_mode" in
      "advertised_svc")
        handle_advertised_svc_network_mode "$pod_fqdn" "$pod_name_ordinal"
        ;;
      "host_network")
        handle_host_network_mode "$pod_fqdn" "$pod_name_ordinal"
        ;;
      *)
        handle_default_network_mode "$pod_fqdn" "$pod_name_ordinal"
        ;;
    esac
    return $?
  }

  local min_lexicographical_pod_name
  local min_lexicographical_pod_ordinal
  min_lexicographical_pod_name=$(min_lexicographical_order_pod "$CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE")
  min_lexicographical_pod_ordinal=$(extract_obj_ordinal "$min_lexicographical_pod_name")
  if is_empty "$min_lexicographical_pod_ordinal"; then
    echo "Failed to get the ordinal of the min lexicographical pod $min_lexicographical_pod_name in init_current_comp_default_nodes_for_scale_out" >&2
    return 1
  fi

  # determine network mode
  local network_mode="default"
  if ! is_empty "$CURRENT_SHARD_ADVERTISED_PORT"; then
    network_mode="advertised_svc"
  elif ! is_empty "$REDIS_CLUSTER_HOST_NETWORK_PORT"; then
    network_mode="host_network"
  fi

  for pod_fqdn in $(echo "$CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE" | tr ',' ' '); do
    local pod_name
    local pod_name_ordinal
    pod_name=${pod_fqdn%%.*}
    pod_name_ordinal=$(extract_obj_ordinal "$pod_name")
    process_pod_by_network_mode "$network_mode" "$pod_fqdn" "$pod_name_ordinal" || return 1
  done
  return 0
}

# initialize the redis cluster primary and secondary nodes, use the min lexicographical pod of each shard as the primary nodes by default.
gen_initialize_redis_cluster_node() {
  local is_primary=$1

  if is_empty "$ALL_SHARDS_POD_NAME_LIST_COMBINED" || is_empty "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"; then
    echo "Error: Required environment variable ALL_SHARDS_POD_NAME_LIST_COMBINED and ALL_SHARDS_POD_FQDN_LIST_COMBINED are not set when generating redis cluster nodes" >&2
    return 1
  fi

  categorize_node_maps() {
    local pod_name="$1"
    local host="$2"
    local port="$3"
    local is_primary="$4"

    local node_addr="$host:$port"

    if equals "$is_primary" "true"; then
      initialize_redis_cluster_primary_nodes["$pod_name"]="$node_addr"
    else
      initialize_redis_cluster_secondary_nodes["$pod_name"]="$node_addr"
    fi
    initialize_pod_name_to_advertise_host_port_map["$pod_name"]="$node_addr"
  }

  # determine if pod should be processed based on primary/secondary role
  should_process_pod() {
    local is_primary="$1"
    local pod_ordinal="$2"
    local min_pod_ordinal="$3"

    if [ "$is_primary" = "true" ]; then
      [ "$pod_ordinal" = "$min_pod_ordinal" ]
    else
      [ "$pod_ordinal" != "$min_pod_ordinal" ]
    fi
  }

  # Initialize node with advertised service configuration
  initialize_advertised_svc_node() {
    local pod_fqdn="$1"
    local pod_name_ordinal="$2"
    local is_primary="$3"
    local pod_name=${pod_fqdn%%.*}

    local pod_host_ip
    local pod_service_port
    pod_service_port=$(get_pod_service_port_by_network_mode "$pod_name") || {
      echo "Failed to get service port for pod: $pod_name" >&2
      return 1
    }
    pod_host_ip=$(get_configured_announce_ip "$pod_fqdn" "$pod_service_port") || {
      echo "Failed to get host IP for pod: $pod_name" >&2
      return 1
    }
    if is_empty "$pod_host_ip"; then
      echo "Failed to get host IP for pod: $pod_name" >&2
      return 1
    fi

    ## the value format of ALL_SHARDS_ADVERTISED_PORT is "shard-98x@falkordb-shard-98x-falkordb-advertised-0:32024,falkordb-shard-98x-falkordb-advertised-1:31318.shard-cq7@falkordb-shard-cq7-falkordb-advertised-0:31828,falkordb-shard-cq7-falkordb-advertised-1:32000"
    local old_ifs="$IFS"
    IFS='.'
    set -f
    local shards
    read -ra shards <<< "$ALL_SHARDS_ADVERTISED_PORT"
    set +f
    IFS="$old_ifs"

    local shard
    for shard in "${shards[@]}"; do
      local shard_name
      shard_name=$(echo "$shard" | cut -d'@' -f1)

      # skip if pod doesn't belong to current shard
      if ! echo "$pod_name" | grep -q "$shard_name"; then
        continue
      fi

      # shard_advertised_infos like "falkordb-shard-98x-falkordb-advertised-0:32024,falkordb-shard-98x-falkordb-advertised-1:31318"
      local old_ifs="$IFS"
      IFS=','
      set -f
      local shard_advertised_infos
      read -ra shard_advertised_infos <<< "$(echo "$shard" | cut -d'@' -f2)"
      set +f
      IFS="$old_ifs"

      local shard_advertised_info
      for shard_advertised_info in "${shard_advertised_infos[@]}"; do
        local shard_advertised_svc
        local shard_advertised_port
        local shard_advertised_svc_ordinal

        shard_advertised_svc=$(echo "$shard_advertised_info" | cut -d':' -f1)
        shard_advertised_port=$(echo "$shard_advertised_info" | cut -d':' -f2)
        shard_advertised_svc_ordinal=$(extract_obj_ordinal "$shard_advertised_svc")

        if [ "$pod_name_ordinal" = "$shard_advertised_svc_ordinal" ]; then
          lb_host=$(extract_lb_host_by_svc_name "${shard_advertised_svc}")
          if [ -n "$lb_host" ]; then
            echo "Found load balancer host for svcName '$shard_advertised_svc', value is '$lb_host'."
            pod_host_ip="$lb_host"
            shard_advertised_port="6379"
          fi
          categorize_node_maps "$pod_name" "$pod_host_ip" "$shard_advertised_port" "$is_primary"
          return 0
        fi
      done
    done
    return 0
  }

  # Initialize node with host network configuration
  initialize_host_network_node() {
    local pod_fqdn="$1"
    local is_primary="$2"
    local pod_name=${pod_fqdn%%.*}

    local pod_host_ip
    local service_port
    service_port=$(get_pod_service_port_by_network_mode "${pod_name}") || {
      echo "Failed to get service port for pod: $pod_name" >&2
      return 1
    }
    pod_host_ip=$(get_configured_announce_ip "$pod_fqdn" "$service_port") || {
      echo "Failed to get host IP for pod: $pod_name" >&2
      return 1
    }
    if is_empty "$pod_host_ip"; then
      echo "Failed to get host IP for pod: $pod_name" >&2
      return 1
    fi

    categorize_node_maps "$pod_name" "$pod_host_ip" "$service_port" "$is_primary"
    return 0
  }

  # Initialize node with default network configuration
  initialize_default_network_node() {
    local pod_fqdn="$1"
    local is_primary="$2"
    local pod_name=${pod_fqdn%%.*}

    local service_port
    service_port=$(get_pod_service_port_by_network_mode "${pod_name}") || {
      echo "Failed to get service_port for pod: $pod_name" >&2
      return 1
    }

    if is_empty "$pod_fqdn"; then
      echo "Failed to get pod $pod_name fqdn from list: $ALL_SHARDS_POD_FQDN_LIST_COMBINED" >&2
      return 1
    fi

    categorize_node_maps "$pod_name" "$pod_fqdn" "$service_port" "$is_primary"
    return 0
  }

  # determine cluster network mode
  local network_mode="default"
  if ! is_empty "$ALL_SHARDS_ADVERTISED_PORT"; then
    network_mode="advertised_svc"
  elif ! is_empty "$REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT"; then
    network_mode="host_network"
  fi

  # get and validate the min lexicographical pod name and ordinal
  local min_lexicographical_pod_name
  local min_lexicographical_pod_ordinal
  min_lexicographical_pod_name=$(min_lexicographical_order_pod "$ALL_SHARDS_POD_NAME_LIST_COMBINED")
  min_lexicographical_pod_ordinal=$(extract_obj_ordinal "$min_lexicographical_pod_name")
  if is_empty "$min_lexicographical_pod_ordinal"; then
    echo "Failed to get the ordinal of the min lexicographical pod $min_lexicographical_pod_name in gen_initialize_redis_cluster_node" >&2
    return 1
  fi

  local pod_name
  local pod_fqdn
  for pod_fqdn in $(echo "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" | tr ',' ' '); do
    local pod_name_ordinal
    pod_name=${pod_fqdn%%.*}
    pod_name_ordinal=$(extract_obj_ordinal "$pod_name") || continue

    # skip pods based on primary/secondary role
    if ! should_process_pod "$is_primary" "$pod_name_ordinal" "$min_lexicographical_pod_ordinal"; then
      continue
    fi
    # initialize pod based on network mode
    case "$network_mode" in
      "advertised_svc")
        initialize_advertised_svc_node "$pod_fqdn" "$pod_name_ordinal" "$is_primary" || return 1
        ;;
      "host_network")
        initialize_host_network_node "$pod_fqdn" "$is_primary" || return 1
        ;;
      "default")
        initialize_default_network_node "$pod_fqdn" "$is_primary" || return 1
        ;;
    esac
  done
  return 0
}

gen_initialize_redis_cluster_primary_node() {
  gen_initialize_redis_cluster_node "true"
}

gen_initialize_redis_cluster_secondary_nodes() {
  gen_initialize_redis_cluster_node "false"
}

initialize_redis_cluster() {
  if is_empty "$ALL_SHARDS_POD_NAME_LIST_COMBINED" || is_empty "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"; then
    echo "Error: Required environment variable ALL_SHARDS_POD_NAME_LIST_COMBINED and ALL_SHARDS_POD_FQDN_LIST_COMBINED are not set when initializing redis cluster" >&2
    return 1
  fi

  # generate primary and secondary nodes
  gen_initialize_redis_cluster_primary_node || return 1
  gen_initialize_redis_cluster_secondary_nodes || return 1

  if [ ${#initialize_redis_cluster_primary_nodes[@]} -eq 0 ] || [ ${#initialize_redis_cluster_primary_nodes[@]} -lt 3 ]; then
    echo "Failed to get primary nodes or the primary nodes count is less than 3" >&2
    return 1
  fi

  # check all the primary nodes are ready
  local primary_nodes=""
  local primary_node_list=()
  for pod_name in "${!initialize_redis_cluster_primary_nodes[@]}"; do
    primary_nodes+="${initialize_redis_cluster_primary_nodes[$pod_name]} "
    primary_node_list+=("${initialize_redis_cluster_primary_nodes[$pod_name]}")
  done
  if ! check_initialize_nodes_ready "${primary_node_list[@]}"; then
    echo "Primary nodes health check failed" >&2
    return 1
  fi

  # check all the secondary nodes are ready
  if [ ${#initialize_redis_cluster_secondary_nodes[@]} -gt 0 ]; then
    secondary_node_list=()
    for pod_name in "${!initialize_redis_cluster_secondary_nodes[@]}"; do
      secondary_node_list+=("${initialize_redis_cluster_secondary_nodes[$pod_name]}")
    done
    if ! check_initialize_nodes_ready "${secondary_node_list[@]}"; then
      echo "Secondary nodes health check failed" >&2
      return 1
    fi
  fi

  # initialize all the primary nodes
  if create_redis_cluster "$primary_nodes"; then
    echo "FalkorDB cluster initialized primary nodes successfully, cluster nodes: $primary_nodes"
  else
    echo "Failed to create falkordb cluster when initializing" >&2
    return 1
  fi

  # get the first primary node to check the cluster
  first_primary_node=$(echo "$primary_nodes" | awk '{print $1}')
  if check_slots_covered "$first_primary_node" "$SERVICE_PORT"; then
    echo "FalkorDB cluster check primary nodes slots covered successfully."
  else
    echo "Failed to create falkordb cluster when checking slots covered" >&2
    return 1
  fi

  # initialize all the secondary nodes
  if [ ${#initialize_redis_cluster_secondary_nodes[@]} -eq 0 ]; then
    echo "No secondary nodes to initialize"
    return 0
  fi

  all_secondaries_ready=true
  for secondary_pod_name in "${!initialize_redis_cluster_secondary_nodes[@]}"; do
    secondary_endpoint_with_port=${initialize_redis_cluster_secondary_nodes["$secondary_pod_name"]}
    # shellcheck disable=SC2001
    mapping_primary_pod_name=$(echo "$secondary_pod_name" | sed 's/-[0-9]*$/-0/')
    mapping_primary_endpoint_with_port=${initialize_pod_name_to_advertise_host_port_map["$mapping_primary_pod_name"]}
    if is_empty "$mapping_primary_endpoint_with_port"; then
      echo "Failed to find the mapping primary node for secondary node: $secondary_pod_name" >&2
      return 1
    fi
    mapping_primary_endpoint=$(echo "$mapping_primary_endpoint_with_port" | cut -d':' -f1)
    mapping_primary_port=$(echo "$mapping_primary_endpoint_with_port" | cut -d':' -f2)
    mapping_primary_cluster_id=$(get_cluster_id "$mapping_primary_endpoint" "$mapping_primary_port")
    echo "mapping_primary_fqdn: $mapping_primary_endpoint, mapping_primary_endpoint_with_port: $mapping_primary_endpoint_with_port, mapping_primary_cluster_id: $mapping_primary_cluster_id"
    if is_empty "$mapping_primary_cluster_id"; then
      echo "Failed to get the cluster id from cluster nodes of the mapping primary node: $mapping_primary_endpoint_with_port" >&2
      return 1
    fi
    replicated_output=$(secondary_replicated_to_primary "$secondary_endpoint_with_port" "$mapping_primary_endpoint_with_port" "$mapping_primary_cluster_id")
    status=$?
    if [ $status -ne 0 ] ; then
      echo "Failed to initialize the secondary node $secondary_pod_name, secondary replicated output: $replicated_output" >&2
      return 1
    fi
    echo "FalkorDB cluster initialized secondary node $secondary_pod_name successfully"
    # waiting for all nodes sync the information
    sleep_when_ut_mode_false 5

    # verify secondary node is already in all primary nodes
    if ! verify_secondary_in_all_primaries "$secondary_pod_name" "${primary_node_list[@]}"; then
      echo "Failed to verify secondary node $secondary_pod_name in all primary nodes" >&2
      all_secondaries_ready=false
      continue
    fi
    echo "Secondary node $secondary_pod_name successfully joined the cluster and verified in all primaries"
  done

  if [ "$all_secondaries_ready" = false ]; then
    echo "Failed to initialize all secondary nodes" >&2
    return 1
  fi
  echo "FalkorDB cluster initialized all secondary nodes successfully"
  return 0
}

verify_secondary_in_all_primaries() {
  local secondary_pod_name="$1"
  local primary_nodes=("$@")
  # Skip the first argument
  shift
  for primary_node in "$@"; do
    local primary_host primary_port
    primary_host=$(echo "$primary_node" | cut -d':' -f1)
    primary_port=$(echo "$primary_node" | cut -d':' -f2)
    retry_count=0
    while ! check_node_in_cluster "$primary_host" "$primary_port" "$secondary_pod_name" && [ $retry_count -lt 30 ]; do
      sleep_when_ut_mode_false 3
      ((retry_count++))
    done
    # shellcheck disable=SC2086
    if [ $retry_count -eq 30 ]; then
      echo "Secondary node $secondary_pod_name not found in primary $primary_node after retry" >&2
      return 1
    fi
  done
  return 0
}

get_scaling_seed() {
  if [[ -z "$CURRENT_SHARD_COMPONENT_NAME" || -z "$CURRENT_SHARD_COMPONENT_SHORT_NAME" ||
        -z "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" ]]; then
    echo "Missing CURRENT_SHARD_COMPONENT_NAME, CURRENT_SHARD_COMPONENT_SHORT_NAME or shard pod list" >&2
    return 1
  fi
  init_other_components_and_pods_info "$CURRENT_SHARD_COMPONENT_SHORT_NAME" "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" \
    "$ALL_SHARDS_COMPONENT_LIST" "$ALL_SHARDS_DELETING_COMPONENT_LIST" "$ALL_SHARDS_UNDELETED_COMPONENT_LIST" >&2 || return 1
  local available_node
  available_node=$(find_exist_available_node) || return 1
  [[ -n "$available_node" ]] || return 1
  echo "$available_node"
}

# Both postProvision and shardAdd can be replayed after a failover or rebuild.
ensure_shard_membership() {
  local available_node="$1" nodes master_id pod endpoint checked=false
  init_current_comp_default_nodes_for_scale_out || return 1
  [[ ${#scale_out_shard_default_primary_node[@]} == 1 ]] || return 1

  nodes=$(get_scaling_nodes "$available_node") || return 1
  master_id=$(get_current_shard_master_id "$nodes") || return 1
  if [[ -z "$master_id" ]]; then
    ensure_cluster_slots_stable "$available_node" || return 1
    checked=true
    scale_out_shard_primary_join_cluster "${scale_out_shard_default_primary_node[@]}" "$available_node" || return 1
    sleep_when_ut_mode_false 5
    nodes=$(get_scaling_nodes "$available_node") || return 1
    master_id=$(get_current_shard_master_id "$nodes") || return 1
    [[ -n "$master_id" ]] || return 1
  fi

  # Include pod-0: it may have been rebuilt after a replica was promoted.
  for pod in "${!scale_out_shard_default_primary_node[@]}" "${!scale_out_shard_default_other_nodes[@]}"; do
    if check_node_in_cluster "${available_node%:*}" "${available_node##*:}" "$pod"; then
      continue
    else
      [[ $? == 1 ]] || return 1
    fi
    if [[ "$checked" == false ]]; then
      ensure_cluster_slots_stable "$available_node" || return 1
      checked=true
    fi
    endpoint=${scale_out_shard_default_primary_node[$pod]:-${scale_out_shard_default_other_nodes[$pod]}}
    secondary_replicated_to_primary "$endpoint" "$available_node" "$master_id" || return 1
  done
}

scale_out_redis_cluster_shard() {
  local available_node
  available_node=$(get_scaling_seed) || return 1
  ensure_shard_membership "$available_node"
}

shard_add_redis_cluster_shard() {
  local available_node nodes master_id target current round
  local remaining selected from_id surplus amount
  local -a shards
  component_matches_shard_name "${KB_ADD_SHARD_NAME:-}" "$CURRENT_SHARD_COMPONENT_NAME" "$CURRENT_SHARD_COMPONENT_SHORT_NAME" || return 1
  available_node=$(get_scaling_seed) || return 1
  ensure_shard_membership "$available_node" || return 1
  # A previous migration may have stopped after membership was complete.
  ensure_cluster_slots_stable "$available_node" || return 1
  IFS=',' read -r -a shards <<< "$ALL_SHARDS_COMPONENT_LIST"
  (( ${#shards[@]} > 0 )) || return 1
  target=$((16384 / ${#shards[@]}))

  # Round zero distributes the move across all sources. Allow at most one
  # top-up per shard plus one, re-reading ownership after each move.
  for ((round=0; round<=${#shards[@]}+1; round++)); do
    nodes=$(get_scaling_nodes "$available_node") || return 1
    master_id=$(get_current_shard_master_id "$nodes") || return 1
    [[ -n "$master_id" ]] || return 1
    current=$(count_node_slots "$nodes" "$master_id") || return 1
    remaining=$((target - current))
    (( remaining > 0 )) || break
    if (( round == 0 )); then
      scale_out_shard_reshard "$available_node" "$master_id" "$remaining" || return 1
      continue
    fi

    # Avoid repeated per-source rounding without taking a donor below target.
    selected=$(select_reshard_source "$nodes" "$master_id" "$target") || return 1
    read -r from_id surplus <<< "$selected" || return 1
    amount=$((remaining < surplus ? remaining : surplus))
    scale_out_shard_reshard_from "$available_node" "$from_id" "$master_id" "$amount" || return 1
  done

  ensure_cluster_slots_stable "$available_node" || return 1
  nodes=$(get_scaling_nodes "$available_node") || return 1
  master_id=$(get_current_shard_master_id "$nodes") || return 1
  [[ -n "$master_id" ]] || return 1
  current=$(count_node_slots "$nodes" "$master_id") || return 1
  (( current >= target ))
}

# A subshell restores both errexit and xtrace even on early returns. Never
# print ACL replies: error messages can include the rejected rule itself.
sync_acl_for_redis_cluster_shard() (
  set +ex
  local fqdn pod_fqdn port info acl_list line username reply
  local -a sources targets rules
  IFS=',' read -ra sources <<< "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
  IFS=',' read -ra targets <<< "$CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE"
  (( ${#targets[@]} > 0 )) || return 1
  for fqdn in "${sources[@]}"; do
    port=$(get_pod_service_port_by_network_mode "${fqdn%%.*}") || return 1
    info=$(get_cluster_info_with_retry "$fqdn" "$port") || continue
    grep -q '^cluster_state:ok[[:space:]]*$' <<< "$info" || continue
    acl_list=$(redis_cli_with_auth -h "$fqdn" -p "$port" ACL LIST 2>/dev/null) || return 1
    [[ -n "$acl_list" ]] || return 0
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      read -r -a rules <<< "$line"
      [[ "${rules[0]}" == user && ${#rules[@]} -gt 2 ]] || return 1
      username=${rules[1]}
      [[ "$username" == default ]] && continue
      for pod_fqdn in "${targets[@]}"; do
        reply=$(redis_cli_with_auth -h "$pod_fqdn" -p "$SERVICE_PORT" ACL SETUSER "$username" "${rules[@]:2}" 2>/dev/null) || return 1
        [[ "$reply" == OK ]] || return 1
        reply=$(redis_cli_with_auth -h "$pod_fqdn" -p "$SERVICE_PORT" ACL SAVE 2>/dev/null) || return 1
        [[ "$reply" == OK ]] || return 1
      done
    done <<< "$acl_list"
    return 0
  done
  return 1
)

scale_in_redis_cluster_shard() {
  local available_node nodes id addr flags rest hostname count removed owners=0
  local -a masters=() replicas=()
  available_node=$(get_scaling_seed) || return 1
  ensure_cluster_slots_stable "$available_node" || return 1
  nodes=$(get_scaling_nodes "$available_node") || return 1

  # Work from one snapshot. Never query a departing pod to rediscover its ID.
  while read -r id addr flags rest; do
    hostname=${addr#*,}
    if [[ "$hostname" == "$CURRENT_SHARD_COMPONENT_NAME-"* ]]; then
      if [[ ",$flags," == *,master,* ]]; then
        masters+=("$id")
      elif [[ ",$flags," == *,slave,* ]]; then
        replicas+=("$id")
      else
        return 1
      fi
    elif [[ ",$flags," == *,master,* && ",$flags," != *,fail,* && ",$flags," != *,fail\?,* ]]; then
      count=$(count_node_slots "$nodes" "$id") || return 1
      if (( count > 0 )); then owners=$((owners+1)); fi
    fi
  done <<< "$nodes"

  if (( ${#masters[@]} + ${#replicas[@]} == 0 )); then
    check_slots_stable "$available_node"
    return $?
  fi
  (( owners >= 3 )) || return 1

  for id in "${masters[@]}"; do
    count=$(count_node_slots "$nodes" "$id") || return 1
    if (( count > 0 )); then
      scale_in_shard_rebalance_to_zero "$available_node" "$id" || return 1
      nodes=$(get_scaling_nodes "$available_node") || return 1
      count=$(count_node_slots "$nodes" "$id") || return 1
      (( count == 0 )) || return 1
    fi
  done

  # Removing a master first would reparent its replicas and trigger a full sync.
  for id in "${replicas[@]}" "${masters[@]}"; do
    scale_in_shard_del_node "$available_node" "$id" || return 1
  done
  nodes=$(get_scaling_nodes "$available_node") || return 1
  while read -r id addr flags rest; do
    [[ "${addr#*,}" != "$CURRENT_SHARD_COMPONENT_NAME-"* ]] || return 1
    for removed in "${replicas[@]}" "${masters[@]}"; do
      [[ "$id" != "$removed" ]] || return 1
    done
  done <<< "$nodes"
  check_slots_stable "$available_node"
}

initialize_or_scale_out_redis_cluster() {
  # TODO: remove random sleep, it's a workaround for the multi components initialization parallelism issue
  sleep_random_second_when_ut_mode_false 10 1

  if is_empty "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" || is_empty "$ALL_SHARDS_POD_NAME_LIST_COMBINED"; then
    echo "Error: Required environment variable ALL_SHARDS_POD_FQDN_LIST_COMBINED and ALL_SHARDS_POD_NAME_LIST_COMBINED and SERVICE_PORT is not set." >&2
    return 1
  fi

  # if the cluster is not initialized, initialize it
  local rc=0
  check_cluster_initialized "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" || rc=$?
  if (( rc == 1 )); then
    echo "FalkorDB Cluster not initialized, initializing..."
    if initialize_redis_cluster; then
      echo "FalkorDB Cluster initialized successfully"
    else
      echo "Failed to initialize FalkorDB Cluster" >&2
      return 1
    fi
  else
    (( rc == 0 )) || return 1
    if ! sync_acl_for_redis_cluster_shard; then
      echo "Failed to sync shard ACLs" >&2
      return 1
    fi
    echo "FalkorDB Cluster already initialized, scaling out the shard..."
    if scale_out_redis_cluster_shard; then
      echo "FalkorDB Cluster scale out shard successfully"
    else
      echo "Failed to scale out FalkorDB Cluster shard" >&2
      return 1
    fi
  fi
  return 0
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
    echo "  --post-provision      initialize the cluster or join shard members"
    echo "  --shard-add           migrate slots to the added shard"
    echo "  --pre-terminate       stop or scale in FalkorDB Cluster Shard"
    exit 0
    ;;
  --post-provision)
    if initialize_or_scale_out_redis_cluster; then
      echo "FalkorDB Cluster initialized or scale out shard successfully"
    else
      echo "Failed to initialize or scale out FalkorDB Cluster shard" >&2
      exit 1
    fi
    exit 0
    ;;
  --shard-add)
    if ! shard_add_redis_cluster_shard; then
      echo "Failed to migrate slots to $CURRENT_SHARD_COMPONENT_NAME" >&2
      exit 1
    fi
    ;;
  --pre-terminate)
    if scale_in_redis_cluster_shard; then
      echo "FalkorDB Cluster scale in shard successfully"
    else
      echo "Failed to scale in FalkorDB Cluster shard" >&2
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
