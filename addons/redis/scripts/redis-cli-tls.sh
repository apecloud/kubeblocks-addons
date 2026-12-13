#!/bin/sh

# Redis 6.0 redis-cli verifies the server using the CA mounted in the component pod.
# Only replace the chart's default TLS flags so explicit client options are preserved.
case "${SERVICE_VERSION:-}" in
  6.0|6.0.*)
    if [ "${REDIS_CLI_TLS_CMD:-}" = "--tls --insecure" ]; then
      export REDIS_CLI_TLS_CMD="--tls --cacert ${TLS_MOUNT_PATH:-/etc/pki/tls}/ca.crt"
    fi
    ;;
esac
