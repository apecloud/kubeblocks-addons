#!/bin/bash

set -e

source /scripts/internal_tls.sh

get_current_pod_fqdn() {
    if [[ -z $CURRENT_POD_NAME ]]; then
        echo "CURRENT_POD_NAME not set"
        exit 1
    fi
    if [[ -z $POD_FQDN_LIST ]]; then
        echo "POD_FQDN_LIST not set"
        exit 1
    fi
    replicas=$(echo "${POD_FQDN_LIST}" | tr ',' '\n')
    echo "$replicas" | grep "$CURRENT_POD_NAME"
}

INFLUXDB_HOSTNAME=$(get_current_pod_fqdn)
echo "INFLUXDB_HOSTNAME=$INFLUXDB_HOSTNAME"
export INFLUXDB_HOSTNAME
configure_internal_tls

if [[ "$NODE_TYPE" == "meta" ]]; then
    influxd-meta config > /var/lib/influxdb/influxdb-meta.generated.conf
    INFLUXDB_META_CONFIG_PATH=/var/lib/influxdb/influxdb-meta.generated.conf
    echo "INFLUXDB_META_CONFIG_PATH=$INFLUXDB_META_CONFIG_PATH"
    export INFLUXDB_META_CONFIG_PATH
else
    if [[ "${TLS_ENABLED:-}" == "true" ]]; then
        export INFLUXDB_HTTP_HTTPS_ENABLED=true
        export INFLUXDB_HTTP_HTTPS_CERTIFICATE="${TLS_MOUNT_PATH:?}/tls.crt"
        export INFLUXDB_HTTP_HTTPS_PRIVATE_KEY="${TLS_MOUNT_PATH:?}/tls.key"
    else
        export INFLUXDB_HTTP_HTTPS_ENABLED=false
    fi
    influxd config > /var/lib/influxdb/influxdb.generated.conf
    INFLUXDB_CONFIG_PATH=/var/lib/influxdb/influxdb.generated.conf
    echo "INFLUXDB_CONFIG_PATH=$INFLUXDB_CONFIG_PATH"
    export INFLUXDB_CONFIG_PATH
fi

exec "$@"
