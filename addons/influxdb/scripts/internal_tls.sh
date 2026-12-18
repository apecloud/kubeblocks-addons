#!/bin/bash

init_internal_tls() {
    internal_tls_enabled=false
    meta_bind=localhost:8091
    [[ "${INTERNAL_TLS_ENABLED:-false}" == true ]] || return 0

    # Dedicated certificates are available independently of native component TLS.
    if [[ -n "${INTERNAL_TLS_MOUNT_PATH:-}" ]]; then
        internal_tls_dir="$INTERNAL_TLS_MOUNT_PATH"
    elif [[ "${TLS_ENABLED:-false}" == true ]]; then
        internal_tls_dir="${TLS_MOUNT_PATH:?TLS_MOUNT_PATH is required for native TLS}"
    else
        return 0
    fi

    local file
    for file in ca.crt tls.crt tls.key; do
        if [[ ! -s "$internal_tls_dir/$file" ]]; then
            echo "Missing internal TLS file: $internal_tls_dir/$file" >&2
            return 1
        fi
    done

    # Go reads the component CA and any additional peer CAs from these paths.
    export SSL_CERT_FILE="$internal_tls_dir/ca.crt"
    export SSL_CERT_DIR="${PEER_CA_DIR:-/etc/pki/peer-ca}"
    if [[ "${NODE_TYPE:-}" == meta ]]; then
        meta_bind=$(hostname -f):8091 || return 1
    fi
    internal_tls_enabled=true
}

init_internal_tls || exit 1

configure_internal_tls() {
    [[ "$internal_tls_enabled" == true ]] || return 0
    if [[ "$NODE_TYPE" == meta ]]; then
        export INFLUXDB_META_HTTPS_ENABLED=true
        export INFLUXDB_META_HTTPS_CERTIFICATE="$internal_tls_dir/tls.crt"
        export INFLUXDB_META_HTTPS_PRIVATE_KEY="$internal_tls_dir/tls.key"
        export INFLUXDB_META_DATA_USE_TLS=true
    else
        export INFLUXDB_META_META_TLS_ENABLED=true
        export INFLUXDB_COORDINATOR_HTTPS_ENABLED=true
        export INFLUXDB_COORDINATOR_HTTPS_CERTIFICATE="$internal_tls_dir/tls.crt"
        export INFLUXDB_COORDINATOR_HTTPS_PRIVATE_KEY="$internal_tls_dir/tls.key"
    fi
}

internal_ctl() {
    if [[ "$internal_tls_enabled" != true ]]; then
        influxd-ctl -bind "${META_ADDRESS:-$meta_bind}" "$@"
    elif [[ "$1" == add-data ]]; then
        # Pod SANs cover individual Meta pods. Bound each attempt for unreachable peers.
        local host
        local -a hosts
        IFS=, read -ra hosts <<< "${META_POD_FQDN_LIST:?Missing Meta pod FQDNs}"
        for host in "${hosts[@]}"; do
            if timeout 10s influxd-ctl -bind-tls -bind "$host:8091" "$@"; then
                return 0
            fi
        done
        return 1
    else
        influxd-ctl -bind-tls -bind "$meta_bind" "$@"
    fi
}

meta_request() {
    if [[ "$internal_tls_enabled" == true ]]; then
        curl -fsS --cacert "$SSL_CERT_FILE" --resolve "$meta_bind:127.0.0.1" "https://$meta_bind/$1"
    else
        curl -fsS "http://$meta_bind/$1"
    fi
}
