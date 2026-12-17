#!/bin/bash

# Meta's TLS flag controls both ends of the internal connections.
internal_tls_dir=${INTERNAL_TLS_MOUNT_PATH:-/etc/pki/internal-tls}
meta_bind=localhost:8091
if [[ "${INTERNAL_TLS_ENABLED:-false}" == true ]]; then
    for file in ca.crt tls.crt tls.key; do
        if [[ ! -s "$internal_tls_dir/$file" ]]; then
            echo "Missing internal TLS file: $internal_tls_dir/$file" >&2
            exit 1
        fi
    done
    export SSL_CERT_FILE="$internal_tls_dir/ca.crt"
    meta_bind=$(hostname -f):8091
fi

configure_internal_tls() {
    [[ "${INTERNAL_TLS_ENABLED:-false}" == true ]] || return 0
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
    local bind="${META_ADDRESS:-$meta_bind}"
    if [[ "${INTERNAL_TLS_ENABLED:-false}" == true ]]; then
        influxd-ctl -bind-tls -bind "$bind" "$@"
    else
        influxd-ctl -bind "$bind" "$@"
    fi
}

meta_request() {
    if [[ "${INTERNAL_TLS_ENABLED:-false}" == true ]]; then
        curl -fsS --cacert "$SSL_CERT_FILE" --resolve "$meta_bind:127.0.0.1" "https://$meta_bind/$1"
    else
        curl -fsS "http://$meta_bind/$1"
    fi
}
