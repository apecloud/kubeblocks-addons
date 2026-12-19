# shellcheck shell=bash

Describe "InfluxDB internal TLS"
  setup_tls() {
    TLS_MOUNT_PATH=$(mktemp -d)
    unset INTERNAL_TLS_MOUNT_PATH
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
  timeout() { shift; "$@"; }
  influxd-ctl() {
    echo "$*"
    [[ "$*" != *"${failed_meta:-none}"* ]]
  }
  curl() { echo "$*"; }

  run_tls() {
    source ../scripts/internal_tls.sh
    configure_internal_tls
    if [[ "$internal_tls_enabled" == true ]]; then
      local dir="${INTERNAL_TLS_MOUNT_PATH:-$TLS_MOUNT_PATH}"
      [[ "$SSL_CERT_FILE" == "$dir/ca.crt" && "$SSL_CERT_DIR" == "$PEER_CA_DIR" ]] || return 1
      if [[ "$NODE_TYPE" == meta ]]; then
        [[ "$INFLUXDB_META_HTTPS_CERTIFICATE" == "$dir/tls.crt" && "$INFLUXDB_META_HTTPS_PRIVATE_KEY" == "$dir/tls.key" ]] || return 1
      else
        [[ "$INFLUXDB_COORDINATOR_HTTPS_CERTIFICATE" == "$dir/tls.crt" && "$INFLUXDB_COORDINATOR_HTTPS_PRIVATE_KEY" == "$dir/tls.key" ]] || return 1
      fi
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
    The line 3 should equal "-fsS --cacert $TLS_MOUNT_PATH/ca.crt --resolve meta-0.example:8091:127.0.0.1 https://meta-0.example:8091/status"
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

  use_dedicated_cert() {
    INTERNAL_TLS_MOUNT_PATH="$TLS_MOUNT_PATH/internal"
    mkdir "$INTERNAL_TLS_MOUNT_PATH"
    cp "$TLS_MOUNT_PATH"/{ca.crt,tls.crt,tls.key} "$INTERNAL_TLS_MOUNT_PATH/"
    rm "$PEER_CA_DIR/ca.crt"
  }

  It "uses the dedicated Meta certificate without native TLS or a peer CA"
    NODE_TYPE=meta
    TLS_ENABLED=false
    use_dedicated_cert
    When run run_tls
    The line 1 should equal "true true"
    The line 3 should include "--cacert $INTERNAL_TLS_MOUNT_PATH/ca.crt"
  End

  It "enables the Data coordinator while the HTTP API remains plaintext"
    NODE_TYPE=data
    META_POD_FQDN_LIST=meta-0.example
    TLS_ENABLED=false
    use_dedicated_cert
    When run run_tls
    The line 1 should equal "true true false"
    The line 2 should include "-bind-tls -bind meta-0.example:8091"
  End

  It "accepts native certificates with one shared CA"
    NODE_TYPE=meta
    rm "$PEER_CA_DIR/ca.crt"
    When run run_tls
    The line 1 should equal "true true"
  End

  It "keeps all endpoints plaintext by default"
    NODE_TYPE=meta
    unset INTERNAL_TLS_ENABLED TLS_ENABLED
    When run run_tls
    The line 1 should equal "off off"
    The line 3 should equal "-fsS http://localhost:8091/status"
  End

  It "keeps the dedicated Data certificate when native TLS is enabled"
    NODE_TYPE=data
    META_POD_FQDN_LIST=meta-0.example
    use_dedicated_cert
    When run run_tls
    The line 1 should equal "true true true"
  End

  It "does not fall back to native TLS when the dedicated key is missing"
    NODE_TYPE=data
    use_dedicated_cert
    rm "$INTERNAL_TLS_MOUNT_PATH/tls.key"
    When run run_tls
    The status should be failure
    The stderr should include "$INTERNAL_TLS_MOUNT_PATH/tls.key"
  End

  It "ignores a dedicated path when internal TLS is disabled"
    NODE_TYPE=meta
    INTERNAL_TLS_ENABLED=false
    INTERNAL_TLS_MOUNT_PATH=/missing
    When run run_tls
    The line 1 should equal "off off"
  End

  It "tries the next Meta pod and stops after registration succeeds"
    NODE_TYPE=data
    META_POD_FQDN_LIST=meta-0.example,meta-1.example,meta-2.example
    failed_meta=meta-0.example
    When run run_tls
    The line 3 should equal "-bind-tls -bind meta-1.example:8091 add-data data-0.example:8088"
    The output should not include "meta-2.example"
  End

  It "fails registration when all Meta pods fail"
    NODE_TYPE=data
    META_POD_FQDN_LIST=meta-0.example,meta-1.example
    failed_meta=meta-
    When run run_tls
    The status should be failure
    The output should include "meta-1.example"
  End

  It "fails closed without a CA"
    NODE_TYPE=meta
    rm "$TLS_MOUNT_PATH/ca.crt"
    When run run_tls
    The status should be failure
    The stderr should include "Missing internal TLS file"
  End
End
