#!/bin/bash

# shellcheck disable=SC2153
# shellcheck disable=SC2034
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

kafka_config_certs_path="/opt/bitnami/kafka/config/certs"
kafka_kraft_config_path="/opt/bitnami/kafka/config/kraft"
kafka_config_path="/opt/bitnami/kafka/config"

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

set_tls_configuration_if_needed() {
  if [[ -z "$TLS_ENABLED" ]] || [[ "$TLS_ENABLED" != "true" ]]; then
    echo "tls is not enabled, skipping TLS configuration"
    return 0
  fi

  # override TLS and auth settings
  export KAFKA_TLS_TYPE="PEM"
  echo "[tls]KAFKA_TLS_TYPE=$KAFKA_TLS_TYPE"
  export KAFKA_CFG_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM=""
  echo "[tls]KAFKA_CFG_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM=$KAFKA_CFG_SSL_ENDPOINT_IDENTIFICATION_ALGORITHM"
  export KAFKA_CERTIFICATE_PASSWORD=""
  echo "[tls]KAFKA_CERTIFICATE_PASSWORD=$KAFKA_CERTIFICATE_PASSWORD"
  export KAFKA_TLS_CLIENT_AUTH=none
  echo "[tls]KAFKA_TLS_CLIENT_AUTH=$KAFKA_TLS_CLIENT_AUTH"

  # override TLS protocol
  export KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP="CONTROLLER:PLAINTEXT,INTERNAL:PLAINTEXT,CLIENT:SSL"
  echo "KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP=$KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP"
  # Todo: enable encrypted transmission inside the service
  #export KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:SSL,INTERNAL:SSL,CLIENT:SSL
  #export KAFKA_CFG_SECURITY_INTER_BROKER_PROTOCOL=SSL
  #echo "KAFKA_CFG_SECURITY_INTER_BROKER_PROTOCOL=SSL"

  mkdir -p "$kafka_config_certs_path"
  if [[ -z "$TLS_CERT_PATH" ]]; then
    TLS_CERT_PATH="/etc/pki/tls"
  fi
  PEM_CA="$TLS_CERT_PATH/ca.crt"
  PEM_CERT="$TLS_CERT_PATH/tls.crt"
  PEM_KEY="$TLS_CERT_PATH/tls.key"
  if [[ -f "$PEM_CERT" ]] && [[ -f "$PEM_KEY" ]]; then
    CERT_DIR="$kafka_config_certs_path"
    PEM_CA_LOCATION="${CERT_DIR}/kafka.truststore.pem"
    PEM_CERT_LOCATION="${CERT_DIR}/kafka.keystore.pem"
      if [[ -f "$PEM_CA" ]]; then
        cp "$PEM_CA" "$PEM_CA_LOCATION"
        cp "$PEM_CERT" "$PEM_CERT_LOCATION"
      else
        echo "[tls]PEM_CA not provided, and auth.tls.pemChainIncluded was not true. One of these values must be set when using PEM type for TLS." >&2
        return 1
      fi

    # Ensure the key used PEM format with PKCS#8
    openssl pkcs8 -topk8 -nocrypt -in "$PEM_KEY" > "${CERT_DIR}/kafka.keystore.key"
    # combined the certificate and private-key for client use
    cat ${CERT_DIR}/kafka.keystore.key ${PEM_CERT_LOCATION} > ${CERT_DIR}/client.combined.key
  else
    echo "[tls]Couldn't find the expected PEM files! They are mandatory when encryption via TLS is enabled." >&2
    return 1
  fi
  export KAFKA_TLS_TRUSTSTORE_FILE="$kafka_config_certs_path/kafka.truststore.pem"
  echo "[tls]KAFKA_TLS_TRUSTSTORE_FILE=$KAFKA_TLS_TRUSTSTORE_FILE"
  return 0
}

convert_server_properties_to_env_var() {
  # cfg setting with props
  # convert server.properties to 'export KAFKA_CFG_{prop}' env variables
  SERVER_PROP_PATH=${SERVER_PROP_PATH:-/bitnami/kafka/config/server.properties}
  SERVER_PROP_FILE=${SERVER_PROP_FILE:-server.properties}

  if [[ -f "$SERVER_PROP_FILE" ]]; then
    IFS='='
    while read -r line; do
      if [[ "$line" =~ ^#.* ]]; then
        continue
      fi
      echo "convert prop ${line}"
      read -ra kv <<< "$line"
      len=${#kv[@]}
      if [[ $len != 2 ]]; then
        echo "line '${line}' has no value; skipped"
        continue
      fi
      env_suffix=${kv[0]^^}
      env_suffix=${env_suffix//./_}
      env_suffix=$(eval echo "${env_suffix}")
      env_value=$(eval echo "${kv[1]}")
      export KAFKA_CFG_${env_suffix}""="${env_value}"
      echo "[cfg]export KAFKA_CFG_${env_suffix}=${env_value}"
    done <$SERVER_PROP_FILE
    unset IFS
  fi
}

override_sasl_configuration() {
  local isZkOrNot="false"
  local defaultLoginModule="org.apache.kafka.common.security.plain.PlainLoginModule required"

  if [[ $(is_sasl_enabled "${isZkOrNot}") == "true" ]]; then
    build_server_jaas_config "${defaultLoginModule}"
    build_if_build_in_enabled
    build_kraft_server_sasl_properties
  fi
}

generate_kraft_cluster_id() {
  if [[ -n "$KAFKA_KRAFT_CLUSTER_ID" ]]; then
    echo KAFKA_KRAFT_CLUSTER_ID="${KAFKA_KRAFT_CLUSTER_ID}"
    kraft_id_len=${#KAFKA_KRAFT_CLUSTER_ID}
    if [[ kraft_id_len -gt 22 ]]; then
      export KAFKA_KRAFT_CLUSTER_ID=$(echo $KAFKA_KRAFT_CLUSTER_ID | cut -b 1-22)
      echo export KAFKA_KRAFT_CLUSTER_ID="${KAFKA_KRAFT_CLUSTER_ID}"
    fi
  fi
}

set_jvm_configuration() {
  # jvm setting
  if [[ -n "$KB_KAFKA_BROKER_HEAP" ]]; then
    export KAFKA_HEAP_OPTS=${KB_KAFKA_BROKER_HEAP}
    echo "[jvm][KB_KAFKA_BROKER_HEAP]export KAFKA_HEAP_OPTS=${KB_KAFKA_BROKER_HEAP}"
  elif [[ -n "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" ]] && [[ "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" =~ ^[0-9]+$ ]] && [[ "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" -gt 0 ]]; then
    local heap_mib=$((KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB * 40 / 100))
    export KAFKA_HEAP_OPTS="-XshowSettings:vm -Xmx${heap_mib}m -Xms${heap_mib}m -Ddepth=64"
    echo "[jvm][KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB]export KAFKA_HEAP_OPTS=${KAFKA_HEAP_OPTS}"
  fi
}

extract_ordinal_from_object_name() {
  local object_name="$1"
  local ordinal="${object_name##*-}"
  echo "$ordinal"
}

parse_advertised_svc_if_exist() {
  local pod_name="${MY_POD_NAME}"
  advertised_svc_host_value=""
  advertised_svc_port_value=""

  if [ "${KB_BROKER_DIRECT_POD_ACCESS}" == "true" ]; then
    echo "KB_BROKER_DIRECT_POD_ACCESS is true, skip parse advertised svc from BROKER_ADVERTISED_PORT: $BROKER_ADVERTISED_PORT."
    return 0
  fi

  if [[ -z "${BROKER_ADVERTISED_PORT}" ]]; then
    if [[ "${BROKER_ADVERTISED_SERVICE_TYPE}" == "LoadBalancer" ]]; then
      echo "Error: LoadBalancer advertised service ports are missing." >&2
      return 1
    fi
    echo "Environment variable BROKER_ADVERTISED_PORT not found. Ignoring."
    return 0
  fi

  # the value format of BROKER_ADVERTISED_PORT is "pod1Svc:advertisedPort1,pod2Svc:advertisedPort2,..."
  IFS=',' read -ra advertised_ports <<< "${BROKER_ADVERTISED_PORT}"
  echo "find advertised_ports:${advertised_ports}"
  local found=false
  pod_name_ordinal=$(extract_ordinal_from_object_name "$pod_name")
  echo "find pod_name_ordinal:${pod_name_ordinal}"
  for advertised_port in "${advertised_ports[@]}"; do
    IFS=':' read -ra parts <<< "$advertised_port"
    local svc_name="${parts[0]}"
    local port="${parts[1]}"
    svc_name_ordinal=$(extract_ordinal_from_object_name "$svc_name")
    echo "find svc_name:${svc_name},port:${port},svc_name_ordinal:${svc_name_ordinal}"
    if [[ "$svc_name_ordinal" == "$pod_name_ordinal" ]]; then
      echo "Found matching svcName and port for podName '$pod_name', BROKER_ADVERTISED_PORT: $BROKER_ADVERTISED_PORT. svcName: $svc_name, port: $port."
      advertised_svc_port_value="$port"
      advertised_svc_host_value="$MY_POD_HOST_IP"
      if [[ "${BROKER_ADVERTISED_SERVICE_TYPE}" == "LoadBalancer" ]]; then
        local entry lb_host=""
        local -a advertised_hosts
        IFS=',' read -ra advertised_hosts <<< "${BROKER_ADVERTISED_HOST}"
        for entry in "${advertised_hosts[@]}"; do
          if [[ "$entry" == *:* && "${entry%%:*}" == "$svc_name" ]]; then
            lb_host="${entry#*:}"
            break
          fi
        done
        if [[ -z "$lb_host" ]]; then
          echo "Error: LoadBalancer ingress not found for service '$svc_name'." >&2
          return 1
        fi
        advertised_svc_host_value="$lb_host"
        # serviceVarRef.port may return the LB's nodePort; clients use the
        # advertised-listener Service port defined in the ComponentDefinition.
        advertised_svc_port_value="9092"
      elif [[ "${BROKER_ADVERTISED_SERVICE_TYPE}" == "ClusterIP" ]] ||
           [[ -z "${BROKER_ADVERTISED_SERVICE_TYPE}" && "$port" == "9092" ]]; then
        advertised_svc_host_value=""
      fi
      # Kafka listener URLs require brackets around IPv6 literals.
      if [[ "$advertised_svc_host_value" == *:* && "$advertised_svc_host_value" != \[*\] ]]; then
        advertised_svc_host_value="[$advertised_svc_host_value]"
      fi
      found=true
      break
    fi
  done

  if [[ "$found" == false ]]; then
    echo "Error: No matching svcName and port found for podName '$pod_name', BROKER_ADVERTISED_PORT: $BROKER_ADVERTISED_PORT. Exiting." >&2
    return 1
  fi
}

check_combined_quorum_voters() {
  local state_file="$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state"
  if [[ -z "$KAFKA_CFG_METADATA_LOG_DIR" || ! -f "$state_file" ]]; then
    echo "[guard]no quorum-state file, skip combined KRaft voter check"
    return 0
  fi

  local content
  if [[ ! -r "$state_file" ]] || ! content=$(<"$state_file"); then
    echo "[guard]cannot read quorum-state, skip combined KRaft voter check"
    return 0
  fi

  # Only version 0 records the static voter set in currentVoters.
  local version_re='"data_version":([0-9]+)'
  local voters_re='"currentVoters":\[([^]]*)\]'
  local voter_id_re='"voterId":([0-9]+)'
  content=${content//[[:space:]]/}
  if [[ ! $content =~ $version_re || ${BASH_REMATCH[1]} != 0 ]]; then
    echo "[guard]unknown or unsupported quorum-state version, skip combined KRaft voter check"
    return 0
  fi
  if [[ ! $content =~ $voters_re || -z ${BASH_REMATCH[1]} ]]; then
    echo "[guard]no currentVoters in quorum-state, skip combined KRaft voter check"
    return 0
  fi

  # Keep the original order for diagnostics and compare unique decimal IDs.
  local current_voters="${BASH_REMATCH[1]}" id
  local -a state_ids=() configured_ids=()
  declare -A state_set=() configured_set=()
  while [[ $current_voters =~ $voter_id_re ]]; do
    id=$((10#${BASH_REMATCH[1]}))
    state_ids+=("$id")
    state_set[$id]=1
    current_voters=${current_voters#*"${BASH_REMATCH[0]}"}
  done
  if [[ ${#state_ids[@]} -eq 0 ]]; then
    echo "[guard]no voter IDs in currentVoters, skip combined KRaft voter check"
    return 0
  fi

  # Include the final delimiter so an empty last entry also fails validation.
  local remaining="${KAFKA_CFG_CONTROLLER_QUORUM_VOTERS}," item id_re='^[0-9]+$' all_present=true
  while [[ -n "$remaining" ]]; do
    item=${remaining%%,*}
    remaining=${remaining#*,}
    id=${item%%@*}
    if [[ ! $id =~ $id_re ]]; then
      echo "[guard]missing or invalid configured voter ID, skip combined KRaft voter check"
      return 0
    fi
    id=$((10#$id))
    configured_ids+=("$id")
    configured_set[$id]=1
    if [[ -z "${state_set[$id]:-}" ]]; then
      all_present=false
    fi
  done

  local IFS=','
  if [[ "$all_present" == true && ${#configured_set[@]} -eq ${#state_set[@]} ]]; then
    echo "[guard]combined KRaft voter set matches quorum-state: ${configured_ids[*]}"
    return 0
  fi

  echo "Error: combined KRaft voter set mismatch: configured [${configured_ids[*]}] vs quorum-state currentVoters [${state_ids[*]}]" >&2
  echo "Combined KRaft does not support horizontal scaling. Restore the original voter set. Set spec.cancel: true on a Running OpsRequest. Otherwise, restore spec.componentSpecs[].replicas and, if changed, offlineInstances and instances to their original values (see the OpsRequest's status.lastConfiguration.components)." >&2
  echo "Do not delete quorum-state unless performing a manual repair." >&2
  return 1
}

set_cfg_metadata() {
  # independent broker component in separate cluster or combine component in combine-cluster need to set advertised.listeners
  if [[ "broker,controller" = "$KAFKA_CFG_PROCESS_ROLES" ]] || [[ "broker" = "$KAFKA_CFG_PROCESS_ROLES" ]]; then
    # A broker-only node is an observer and can discard quorum-state to pick up controller changes.
    # A combined node is a voter and must retain its vote and voter set across restarts.
    if [[ "broker" = "$KAFKA_CFG_PROCESS_ROLES" && -f "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state" ]]; then
      echo "[action]Removing quorum-state file when restart."
      rm -f "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state"
    fi

    current_pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$POD_FQDN_LIST" "$MY_POD_NAME")
    if is_empty "$current_pod_fqdn"; then
      echo "Error: Failed to get current pod: $MY_POD_NAME fqdn from pod fqdn list: $POD_FQDN_LIST. Exiting." >&2
      return 1
    fi

    if ! parse_advertised_svc_if_exist ; then
      echo "Error: Failed to parse advertised svc from BROKER_ADVERTISED_PORT: $BROKER_ADVERTISED_PORT. Exiting." >&2
      return 1
    fi

    if [ -n "$advertised_svc_host_value" ] && [ -n "$advertised_svc_port_value" ]; then
      # Use the per-broker external endpoint for NodePort or LoadBalancer.
      advertised_endpoint="${advertised_svc_host_value}:${advertised_svc_port_value}"
      export KAFKA_CFG_ADVERTISED_LISTENERS="INTERNAL://${current_pod_fqdn}:9094,CLIENT://${advertised_endpoint}"
      echo "[cfg]KAFKA_CFG_ADVERTISED_LISTENERS=$KAFKA_CFG_ADVERTISED_LISTENERS"
    elif [ "${KB_BROKER_DIRECT_POD_ACCESS}" == "true" ]; then
      export KAFKA_CFG_ADVERTISED_LISTENERS="INTERNAL://${current_pod_fqdn}:9094,CLIENT://${MY_POD_IP}:9092"
      echo "[cfg]KAFKA_CFG_ADVERTISED_LISTENERS=$KAFKA_CFG_ADVERTISED_LISTENERS"
    else
      # default, use headless service url as client connection
      export KAFKA_CFG_ADVERTISED_LISTENERS="INTERNAL://${current_pod_fqdn}:9094,CLIENT://${current_pod_fqdn}:9092"
      echo "[cfg]KAFKA_CFG_ADVERTISED_LISTENERS=$KAFKA_CFG_ADVERTISED_LISTENERS"
    fi
  fi

  if [[ "broker" = "$KAFKA_CFG_PROCESS_ROLES" ]]; then
    # override node.id setting
    # increments based on a specified base to avoid conflicts with controller settings
    INDEX=$(echo $MY_POD_NAME | grep -o "\-[0-9]\+\$")
    INDEX=${INDEX#-}
    BROKER_NODE_ID=$(( $INDEX + $BROKER_MIN_NODE_ID ))
    export KAFKA_CFG_NODE_ID="$BROKER_NODE_ID"
    export KAFKA_CFG_BROKER_ID="$BROKER_NODE_ID"
    echo "[cfg]KAFKA_CFG_NODE_ID=$KAFKA_CFG_NODE_ID"

    # generate KAFKA_CFG_CONTROLLER_QUORUM_VOTERS for broker if not a combine-cluster
    local pod_index
    local pod_fqdn
    local voters=""
    IFS=',' read -r -a controller_pod_name_list <<< "$CONTROLLER_POD_NAME_LIST"
    for pod_name in "${controller_pod_name_list[@]}"; do
      # pod_fqdn format: kafka-controller-0.kafka-controller-headless.svc.cluster.local, get pod_index from pod_fqdn
      pod_index=$(extract_ordinal_from_object_name "$pod_name")
      pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$CONTROLLER_POD_FQDN_LIST" "$pod_name")
      local voter="${pod_index}@${pod_fqdn}:9093"
      voters="${voters},${voter}"
    done
    voters=${voters#,}
    export KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="$voters"
    echo "[cfg]export KAFKA_CFG_CONTROLLER_QUORUM_VOTERS=$KAFKA_CFG_CONTROLLER_QUORUM_VOTERS,for kafka-broker."
  else
    if [[ "controller" = "$KAFKA_CFG_PROCESS_ROLES" ]] && [[ -n "$KB_KAFKA_CONTROLLER_HEAP" ]]; then
      export KAFKA_HEAP_OPTS=${KB_KAFKA_CONTROLLER_HEAP}
      echo "[jvm][KB_KAFKA_CONTROLLER_HEAP]export KAFKA_HEAP_OPTS=${KB_KAFKA_CONTROLLER_HEAP}"
    elif [[ "controller" = "$KAFKA_CFG_PROCESS_ROLES" ]] && [[ -n "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" ]] && [[ "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" =~ ^[0-9]+$ ]] && [[ "$KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB" -gt 0 ]]; then
      local heap_mib=$((KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB * 40 / 100))
      export KAFKA_HEAP_OPTS="-XshowSettings:vm -Xmx${heap_mib}m -Xms${heap_mib}m -Ddepth=64"
      echo "[jvm][KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB]export KAFKA_HEAP_OPTS=${KAFKA_HEAP_OPTS}"
    fi
    # generate node.id
    ID="${MY_POD_NAME#${COMPONENT_NAME}-}"
    export KAFKA_CFG_NODE_ID="$((ID + 0))"
    export KAFKA_CFG_BROKER_ID="$((ID + 0))"
    echo "[cfg]KAFKA_CFG_NODE_ID=$KAFKA_CFG_NODE_ID"

    # generate KAFKA_CFG_CONTROLLER_QUORUM_VOTERS if is a combine-cluster or controller
    local pod_index
    local pod_fqdn
    local voters=""
    IFS=',' read -r -a pod_name_list <<< "$POD_NAME_LIST"
    for pod_name in "${pod_name_list[@]}"; do
      # pod_fqdn format: kafka-controller-0.kafka-controller-headless.svc.cluster.local, get pod_index from pod_fqdn
      pod_index=$(extract_ordinal_from_object_name "$pod_name")
      pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$POD_FQDN_LIST" "$pod_name")
      local voter="${pod_index}@${pod_fqdn}:9093"
      voters="${voters},${voter}"
    done
    voters=${voters#,}
    export KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="$voters"
    echo "[cfg]export KAFKA_CFG_CONTROLLER_QUORUM_VOTERS=$KAFKA_CFG_CONTROLLER_QUORUM_VOTERS,for kafka-server."
    if [[ "broker,controller" = "$KAFKA_CFG_PROCESS_ROLES" ]]; then
      check_combined_quorum_voters || return 1
    fi
  fi
}

set_log_config() {
  # log to file, ref: https://github.com/bitnami/containers/issues/11360#issuecomment-1315860087
  # reload4j manual: https://reload4j.qos.ch/manual.html
  LOG_DIR="$KAFKA_VOLUME_DIR/logs"
  mkdir -p $LOG_DIR
  sed -i "s/^log4j.rootLogger=\(.*\)$/log4j.rootLogger=\1, R/" /opt/bitnami/kafka/config/log4j.properties
  cat << EOF >> /opt/bitnami/kafka/config/log4j.properties
log4j.appender.R=org.apache.log4j.RollingFileAppender
log4j.appender.R.File=$LOG_DIR/kafka.log
log4j.appender.R.MaxFileSize=100MB
# Keep one backup file
log4j.appender.R.MaxBackupIndex=1
log4j.appender.R.layout=org.apache.log4j.PatternLayout
log4j.appender.R.layout.ConversionPattern=[%d] %p %m (%c)%n
EOF
  echo "[cfg]log to $LOG_DIR log4j configuration added."
}

start_server() {
  load_common_library
  set_tls_configuration_if_needed
  convert_server_properties_to_env_var
  override_sasl_configuration
  generate_kraft_cluster_id
  set_jvm_configuration
  set_cfg_metadata
  set_log_config

  exec /entrypoint.sh /run.sh
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
start_server
