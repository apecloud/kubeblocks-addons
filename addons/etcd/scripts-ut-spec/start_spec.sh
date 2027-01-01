# shellcheck shell=bash
# shellcheck disable=SC2329

# shellcheck source=addons/etcd/scripts-ut-spec/utils.sh
source ./utils.sh

Describe 'etcd startup configuration'
  prepare_scripts() {
    export pod_dir="$SHELLSPEC_TMPBASE/start"
    mkdir -p "$pod_dir/scripts" "$pod_dir/bin"
    for script in common.sh start.sh; do
      sed 's|/scripts/|./scripts/|g' "../scripts/$script" > "$pod_dir/scripts/$script"
    done
    generate_common_library "$pod_dir/scripts/kb-common.sh"
    cat > "$pod_dir/bin/etcd" <<'EOF'
#!/bin/sh
[ "$1" = --config-file ] && [ "$2" = "$CONFIG_FILE_PATH" ]
EOF
    chmod +x "$pod_dir/bin/etcd"
  }
  BeforeAll prepare_scripts

  setup() {
    export CONFIG_TEMPLATE_PATH="$pod_dir/template" CONFIG_FILE_PATH="$pod_dir/etcd.conf"
    export BACKUP_DIR="" CLUSTER_NAME=test CURRENT_POD_NAME=etcd-0
    export PEER_FQDNS=etcd-0.headless,etcd-1.headless PEER_ENDPOINT="" COMPONENT_REPLICAS=2
    export TLS_ENABLED=true CLIENT_TLS=true PEER_TLS=true TLS_MOUNT_PATH=/tls
    rm -f "$CONFIG_FILE_PATH"
    cat > "$CONFIG_TEMPLATE_PATH" <<'EOF'
name: stale
initial-cluster: stale
initial-cluster-token: stale
advertise-client-urls: stale
initial-advertise-peer-urls: stale
listen-client-urls: stale
listen-peer-urls: stale
initial-cluster-state: 'new'
client-transport-security:
peer-transport-security:
EOF
  }
  BeforeEach setup

  start() {
    (cd "$pod_dir" && PATH="$pod_dir/bin:$PATH" bash scripts/start.sh) > "$pod_dir/log" 2>&1 || {
      cat "$pod_dir/log" >&2
      return 1
    }
    cat "$CONFIG_FILE_PATH"
  }

  It 'replaces runtime keys and fills both empty TLS placeholders exactly once'
    expected=$(cat <<'EOF'
initial-cluster-state: 'new'
name: etcd-0
initial-cluster-token: test
listen-peer-urls: https://0.0.0.0:2380
listen-client-urls: https://0.0.0.0:2379
initial-advertise-peer-urls: https://etcd-0.headless:2380
advertise-client-urls: https://etcd-0.headless:2379
initial-cluster: etcd-0=https://etcd-0.headless:2380,etcd-1=https://etcd-1.headless:2380
client-transport-security:
  cert-file: /tls/cert.pem
  key-file: /tls/key.pem
  client-cert-auth: true
  trusted-ca-file: /tls/ca.pem
  auto-tls: false
peer-transport-security:
  cert-file: /tls/cert.pem
  key-file: /tls/key.pem
  client-cert-auth: true
  trusted-ca-file: /tls/ca.pem
  auto-tls: false
  allowed-cn:
  allowed-hostname:
EOF
)
    When call start
    The status should be success
    The stdout should eq "$expected"
  End

  It 'preserves reconfigured values and multiline cipher suites after YAML serialization'
    cat > "$CONFIG_TEMPLATE_PATH" <<'EOF'
peer-transport-security: {}
heartbeat-interval: 200
client-transport-security: null
cipher-suites: [
  TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
  TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
]
logger: zap
EOF
    When call start
    The status should be success
    The stdout should include "$(grep -v transport-security "$CONFIG_TEMPLATE_PATH")"
    The stdout should include 'advertise-client-urls: https://etcd-0.headless:2379'
    The stdout should include 'initial-advertise-peer-urls: https://etcd-0.headless:2380'
    The stdout should include 'client-transport-security:
  cert-file: /tls/cert.pem'
    The stdout should include 'peer-transport-security:
  cert-file: /tls/cert.pem'
  End

  Describe 'with existing TLS blocks'
    old_blocks() {
      cat > "$CONFIG_TEMPLATE_PATH" <<'EOF'
client-transport-security:
  cert-file: stale

  key-file: stale
peer-transport-security:
  trusted-ca-file: stale
snapshot-count: 25000
EOF
    }
    BeforeEach old_blocks

    It 'drops both blocks when TLS is disabled'
      TLS_ENABLED=false
      When call start
      The status should be success
      The stdout should not include 'transport-security'
      The stdout should not include 'stale'
      The stdout should not include 'https://'
      The stdout should include 'snapshot-count: 25000'
      The stdout should include 'initial-advertise-peer-urls: http://etcd-0.headless:2380'
    End

    It 'replaces only client TLS when peer TLS is disabled'
      PEER_TLS=false
      When call start
      The status should be success
      The stdout should not include 'stale'
      The stdout should not include 'peer-transport-security'
      The stdout should include 'client-transport-security:
  cert-file: /tls/cert.pem'
      The stdout should include 'listen-client-urls: https://'
      The stdout should include 'listen-peer-urls: http://'
    End
  End

  It 'adds peer TLS without placeholders and tolerates a missing old state'
    CLIENT_TLS=false
    echo 'initial-cluster-state: new' > "$CONFIG_TEMPLATE_PATH"
    echo 'name: etcd-0' > "$CONFIG_FILE_PATH"
    When call start
    The status should be success
    The stdout should include 'initial-cluster-state: new'
    The stdout should not include 'client-transport-security'
    The stdout should include 'peer-transport-security:
  cert-file: /tls/cert.pem'
    The stdout should include 'listen-peer-urls: https://'
    The stdout should include 'listen-client-urls: http://'
  End

  It 'falls back to the template when the old state is null'
    echo 'initial-cluster-state: null' > "$CONFIG_FILE_PATH"
    When call start
    The status should be success
    The stdout should include "initial-cluster-state: 'new'"
    The stdout should not include 'initial-cluster-state: null'
  End

  restart_twice() {
    start >/dev/null && start | grep '^initial-cluster-state:'
  }

  It 'retains the state from data-load.sh across restarts without duplicates'
    echo "initial-cluster-state:    'existing'  " > "$CONFIG_FILE_PATH"
    When call restart_twice
    The status should be success
    The stdout should eq 'initial-cluster-state: existing'
  End

  It 'fails before launching etcd if the current pod is absent from the FQDN list'
    CURRENT_POD_NAME=etcd-2
    When call start
    The status should be failure
    The stderr should include 'etcd-2'
    The file "$CONFIG_FILE_PATH" should not be exist
  End
End
