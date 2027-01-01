#!/bin/bash
set -exo pipefail

default_template_conf="$CONFIG_TEMPLATE_PATH"
default_conf="$CONFIG_FILE_PATH"

# shellcheck disable=SC1091
. "/scripts/common.sh"

parse_config_value() {
  local key="$1"
  local config_file="$2"
  grep "^$key:" "$config_file" | cut -d: -f2- | xargs
}

setup_protocols_and_cluster() {
  peer_protocol="http"
  client_protocol="http"

  [ "$TLS_ENABLED" = "true" ] && [ "$PEER_TLS" = "true" ] && peer_protocol="https"
  [ "$TLS_ENABLED" = "true" ] && [ "$CLIENT_TLS" = "true" ] && client_protocol="https"

  log "Set protocols: peer=$peer_protocol, client=$client_protocol"

  # Get my endpoint
  my_peer_endpoint=$(get_target_pod_fqdn_from_pod_fqdn_vars "$PEER_FQDNS" "$CURRENT_POD_NAME")
  [ -z "$my_peer_endpoint" ] && error_exit "Failed to get current pod: $CURRENT_POD_NAME fqdn from peer fqdn list: $PEER_FQDNS"
  my_peer_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$CURRENT_POD_NAME" "$my_peer_endpoint")

  # Generate cluster configuration
  cluster_config=""
  if [ -n "$PEER_ENDPOINT" ]; then
    log "Using PEER_ENDPOINT for cluster configuration"
    IFS=',' read -ra endpoints <<<"$PEER_ENDPOINT"
    if [ "${#endpoints[@]}" -ne "$COMPONENT_REPLICAS" ]; then
      log "PEER_ENDPOINT cannot parse enough endpoints, fallback to use PEER_FQDNS"
    else
      for endpoint in "${endpoints[@]}"; do
        local hostname target_endpoint
        if [[ "$endpoint" == *":"* ]]; then
          hostname="${endpoint%:*}"
          target_endpoint="${endpoint#*:}"
        else
          hostname="$endpoint"
          target_endpoint="$endpoint"
        fi
        target_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$hostname" "$target_endpoint")
        cluster_config="${cluster_config:+$cluster_config,}$hostname=$peer_protocol://$target_endpoint:2380"
      done
      return
    fi
  fi

  if [ -n "$PEER_FQDNS" ]; then
    log "Using PEER_FQDNS for cluster configuration"
    IFS=',' read -ra fqdns <<<"$PEER_FQDNS"
    for fqdn in "${fqdns[@]}"; do
      local hostname="${fqdn%%.*}"
      cluster_config="${cluster_config:+$cluster_config,}$hostname=$peer_protocol://$fqdn:2380"
    done
    return
  fi

  error_exit "Neither PEER_ENDPOINT nor PEER_FQDNS is available"
}

update_etcd_conf() {
  # Preserve the state set by data-load.sh before replacing the runtime file.
  local initial_cluster_state=""
  if [ -f "$default_conf" ]; then
    initial_cluster_state=$(parse_config_value "initial-cluster-state" "$default_conf" || true)
    case "$initial_cluster_state" in
      new|existing) ;;
      *) initial_cluster_state="" ;;
    esac
  fi

  setup_protocols_and_cluster

  # The Parameters controller may reorder keys or serialize empty TLS maps as null or {}.
  awk -v state="$initial_cluster_state" '
    in_tls && !/^[^[:space:]]/ { next }
    { in_tls = 0 }
    /^(client|peer)-transport-security:/ { in_tls = 1; next }
    /^(name|initial-cluster-token|initial-cluster):/ { next }
    /^(listen-peer-urls|listen-client-urls|initial-advertise-peer-urls|advertise-client-urls):/ { next }
    state != "" && /^initial-cluster-state:/ { next }
    { print }
  ' "$default_template_conf" > "$default_conf"

  cat >> "$default_conf" <<EOF
name: $CURRENT_POD_NAME
initial-cluster-token: $CLUSTER_NAME
listen-peer-urls: $peer_protocol://0.0.0.0:2380
listen-client-urls: $client_protocol://0.0.0.0:2379
initial-advertise-peer-urls: $peer_protocol://$my_peer_endpoint:2380
advertise-client-urls: $client_protocol://$my_peer_endpoint:2379
initial-cluster: $cluster_config
EOF
  if [ -n "$initial_cluster_state" ]; then
    echo "initial-cluster-state: $initial_cluster_state" >> "$default_conf"
  fi
  if [ "$client_protocol" = "https" ]; then
    cat >> "$default_conf" <<EOF
client-transport-security:
  cert-file: $TLS_MOUNT_PATH/cert.pem
  key-file: $TLS_MOUNT_PATH/key.pem
  client-cert-auth: true
  trusted-ca-file: $TLS_MOUNT_PATH/ca.pem
  auto-tls: false
EOF
  fi
  if [ "$peer_protocol" = "https" ]; then
    cat >> "$default_conf" <<EOF
peer-transport-security:
  cert-file: $TLS_MOUNT_PATH/cert.pem
  key-file: $TLS_MOUNT_PATH/key.pem
  client-cert-auth: true
  trusted-ca-file: $TLS_MOUNT_PATH/ca.pem
  auto-tls: false
  allowed-cn:
  allowed-hostname:
EOF
  fi
}

restore() {
  if [ -d "$DATA_DIR" ]; then
    if [ -n "$(find "$DATA_DIR" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      log "Existing data directory $DATA_DIR detected, skipping snapshot restore when restart etcd"
      return 0
    fi
  fi

  files=("$BACKUP_DIR"/*)
  [ ${#files[@]} -eq 0 ] || [ ! -e "${files[0]}" ] && error_exit "No backup file found in $BACKUP_DIR or directory is empty."

  backup_file="${files[0]}"
  check_backup_file "$backup_file"

  name=$(parse_config_value "name" "$default_conf")
  advertise_urls=$(parse_config_value "initial-advertise-peer-urls" "$default_conf")
  cluster=$(parse_config_value "initial-cluster" "$default_conf")
  cluster_token=$(parse_config_value "initial-cluster-token" "$default_conf")
  etcdutl snapshot restore "$backup_file" \
    --data-dir="$DATA_DIR" \
    --name="$name" \
    --initial-advertise-peer-urls="$advertise_urls" \
    --initial-cluster="$cluster" \
    --initial-cluster-token="$cluster_token"
  rm -rf "$BACKUP_DIR"
}

main() {
  update_etcd_conf

  log "Updated etcd.conf:"
  cat "$default_conf"

  [ -d "$BACKUP_DIR" ] && restore

  log "Starting etcd with updated configuration..."
  exec etcd --config-file "$default_conf"
}

# Shellspec magic
setup_shellspec

# main
load_common_library
main "$@"
