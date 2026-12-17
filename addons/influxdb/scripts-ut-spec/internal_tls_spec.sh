# shellcheck shell=bash

Describe "InfluxDB internal TLS"
  setup_tls() {
    TLS_MOUNT_PATH=$(mktemp -d)
    TLS_ENABLED=true
    INTERNAL_TLS_ENABLED=true
    PEER_CA_DIR="$TLS_MOUNT_PATH/peer"
    mkdir "$PEER_CA_DIR"
    echo peer > "$PEER_CA_DIR/ca.crt"
    for file in ca.crt tls.crt tls.key; do
      echo test > "$TLS_MOUNT_PATH/$file"
    done
  }
  cleanup_tls() {
    rm -rf "$TLS_MOUNT_PATH"
  }
  BeforeEach 'setup_tls'
  AfterEach 'cleanup_tls'

  hostname() { echo meta-0.example; }
  influxd-ctl() { echo "$*"; }
  curl() { echo "$*"; }

  run_tls() {
    source ../scripts/internal_tls.sh
    configure_internal_tls
    if [[ "$TLS_ENABLED" == true && "${INTERNAL_TLS_ENABLED:-false}" == true ]]; then
      [[ "$SSL_CERT_FILE" == "$TLS_MOUNT_PATH/ca.crt" && "$SSL_CERT_DIR" == "$PEER_CA_DIR" ]] || return 1
    fi
    case "$NODE_TYPE" in
      meta)
        echo "${INFLUXDB_META_HTTPS_ENABLED:-off} ${INFLUXDB_META_DATA_USE_TLS:-off}"
        internal_ctl add-meta meta-1.example:8091
        meta_request status
        ;;
      data)
        echo "${INFLUXDB_META_META_TLS_ENABLED:-off} ${INFLUXDB_COORDINATOR_HTTPS_ENABLED:-off} $TLS_ENABLED"
        internal_ctl add-data data-0.example:8088
        ;;
    esac
  }

  It "verifies Meta HTTPS and uses TLS for Raft and Data"
    NODE_TYPE=meta
    When run run_tls
    The line 1 should equal "true true"
    The line 2 should equal "-bind-tls -bind meta-0.example:8091 add-meta meta-1.example:8091"
    The line 3 should equal "-fsS --cacert $TLS_MOUNT_PATH/ca.crt https://meta-0.example:8091/status"
  End

  It "uses the Meta pod DNS covered by the component certificate"
    NODE_TYPE=data
    META_ADDRESS=meta.example:8091
    META_POD_FQDN_LIST=meta-0.example,meta-1.example
    When run run_tls
    The line 1 should equal "true true true"
    The line 2 should equal "-bind-tls -bind meta-0.example:8091 add-data data-0.example:8088"
  End

  It "defaults to plaintext internally even when external TLS is on"
    NODE_TYPE=data
    META_ADDRESS=meta.example:8091
    TLS_ENABLED=true
    unset INTERNAL_TLS_ENABLED
    rm "$TLS_MOUNT_PATH/ca.crt"
    When run run_tls
    The line 1 should equal "off off true"
    The line 2 should equal "-bind meta.example:8091 add-data data-0.example:8088"
  End

  It "keeps internal traffic plaintext until cluster TLS is enabled"
    NODE_TYPE=meta
    TLS_ENABLED=false
    rm "$PEER_CA_DIR/ca.crt"
    When run run_tls
    The line 1 should equal "off off"
    The line 2 should equal "-bind localhost:8091 add-meta meta-1.example:8091"
    The line 3 should equal "-fsS http://localhost:8091/status"
  End

  It "fails closed without the peer CA"
    NODE_TYPE=meta
    rm "$PEER_CA_DIR/ca.crt"
    When run run_tls
    The status should be failure
    The stderr should include "$PEER_CA_DIR/ca.crt"
  End

  It "fails closed without a CA"
    NODE_TYPE=meta
    rm "$TLS_MOUNT_PATH/ca.crt"
    When run run_tls
    The status should be failure
    The stderr should include "Missing internal TLS file"
  End
End
