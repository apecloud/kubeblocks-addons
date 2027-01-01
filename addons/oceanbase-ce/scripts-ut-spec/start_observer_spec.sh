# shellcheck shell=bash

Describe "OceanBase CE start_observer"
  setup() {
    work=$(mktemp -d)
    sed 's|/kb-config/oceanbase.conf|./oceanbase.conf|g' ../scripts/utils.sh > "$work/utils.sh"
    cd "$work" || return
    # shellcheck disable=SC1091
    source ./utils.sh >/dev/null
    # shellcheck disable=SC2329 # Called by start_observer.
    get_pod_ip() { echo 127.0.0.1; }
    export OB_OBSERVER_BIN=./observer OB_HOME_DIR=/home/admin OB_SERVICE_PORT=2881
    export OB_COMPONENT_NAME=ob POD_NAME=ob-1 ZONE_NAME=zone1 OB_RPC_PORT=2882
    cat > observer <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 && $1 != -o ]]; do shift; done
echo "$2" > optstr
[[ $# == 2 ]]
EOF
    chmod +x observer
  }
  cleanup() { rm -rf "$work"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  It "passes normalized configuration with spaces in values as one -o argument"
    printf '\r\n  # settings\r\n  cpu_count = 4  \r\n\t\n\tmemory_limit\t=\t6G\t\r\nlabel = two words\r\n\n' > oceanbase.conf
    When call start_observer
    The status should be success
    The output should be present
    The contents of file optstr should eq "config_additional_dir=/home/admin/store/etc,cpu_count=4,memory_limit=6G,label=two words"
  End

  It "keeps built-in defaults for a file containing only whitespace and comments"
    start_observer >/dev/null
    defaults=$(cat optstr)
    printf '  \r\n\t# comment\r\n' > oceanbase.conf
    When call start_observer
    The status should be success
    The output should be present
    The contents of file optstr should eq "$defaults"
  End
End
