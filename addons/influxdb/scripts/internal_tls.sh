#!/bin/bash

internal_tls_enabled=false
meta_bind=localhost:8091
if [[ "${TLS_ENABLED:-false}" == true && "${INTERNAL_TLS_ENABLED:-false}" == true ]]; then
    internal_tls_enabled=true
    # Go loads our CA from SSL_CERT_FILE and the other component's CA from SSL_CERT_DIR.
    export SSL_CERT_FILE="$TLS_MOUNT_PATH/ca.crt"
    export SSL_CERT_DIR="${PEER_CA_DIR:-/etc/pki/peer-ca}"
    for file in "$SSL_CERT_FILE" "$TLS_MOUNT_PATH/tls.crt" "$TLS_MOUNT_PATH/tls.key" "$SSL_CERT_DIR/ca.crt"; do
        if [[ ! -s "$file" ]]; then
            echo "Missing internal TLS file: $file" >&2
            exit 1
        fi
    done
    meta_bind=$(hostname -f):8091
fi

configure_internal_tls() {
    [[ "$internal_tls_enabled" == true ]] || return 0
    if [[ "$NODE_TYPE" == meta ]]; then
        export INFLUXDB_META_HTTPS_ENABLED=true
        export INFLUXDB_META_HTTPS_CERTIFICATE="$TLS_MOUNT_PATH/tls.crt"
        export INFLUXDB_META_HTTPS_PRIVATE_KEY="$TLS_MOUNT_PATH/tls.key"
        export INFLUXDB_META_DATA_USE_TLS=true
    else
        export INFLUXDB_META_META_TLS_ENABLED=true
        export INFLUXDB_COORDINATOR_HTTPS_ENABLED=true
        export INFLUXDB_COORDINATOR_HTTPS_CERTIFICATE="$TLS_MOUNT_PATH/tls.crt"
        export INFLUXDB_COORDINATOR_HTTPS_PRIVATE_KEY="$TLS_MOUNT_PATH/tls.key"
    fi
}

internal_ctl() {
    local bind="${META_ADDRESS:-$meta_bind}"
    if [[ "$internal_tls_enabled" == true ]]; then
        # Meta's component certificate covers pod FQDNs, not the service name.
        if [[ "$1" == add-data ]]; then
            bind="${META_POD_FQDN_LIST%%,*}:8091"
        fi
        influxd-ctl -bind-tls -bind "$bind" "$@"
    else
        influxd-ctl -bind "$bind" "$@"
    fi
}

meta_request() {
    if [[ "$internal_tls_enabled" == true ]]; then
        curl -fsS --cacert "$SSL_CERT_FILE" "https://$meta_bind/$1"
    else
        curl -fsS "http://$meta_bind/$1"
    fi
}
