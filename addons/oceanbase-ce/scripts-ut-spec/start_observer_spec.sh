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

Describe "OceanBase CE start_observer_with_exsting_configs"
  recovery_setup() {
    work=$(mktemp -d)
    export OB_CGROUP_ROOT="$work/cgroup" OB_OBSERVER_BIN="$work/observer"
    # shellcheck disable=SC1091
    source ../scripts/utils.sh >/dev/null
    cat > "$OB_OBSERVER_BIN" <<'EOF'
#!/usr/bin/env bash
work=${0%/*}
echo "$#" > "$work/argc"
if [[ $# -eq 0 ]]; then
  : > "$work/optstr"
  exit 0
elif [[ $# -eq 2 && "$1" == "-o" ]]; then
  echo "$2" > "$work/optstr"
  exit 0
fi
exit 2
EOF
    chmod +x "$OB_OBSERVER_BIN"
  }
  recovery_cleanup() { rm -rf "$work"; }
  BeforeEach 'recovery_setup'
  AfterEach 'recovery_cleanup'

  write_limits() {
    local root="$OB_CGROUP_ROOT"
    mkdir -p "$root/cpu" "$root/memory"
    case "$1" in
      v2) echo "$2" > "$root/cpu.max" ;;
      v1)
        echo "${2% *}" > "$root/cpu/cpu.cfs_quota_us"
        echo "${2#* }" > "$root/cpu/cpu.cfs_period_us"
        ;;
    esac
    case "$3" in
      v2) echo "$4" > "$root/memory.max" ;;
      v1) echo "$4" > "$root/memory/memory.limit_in_bytes" ;;
    esac
  }

  Context "container limits"
    Parameters
      v2 '400000 100000' v2 6442450944 'cpu_count=4,memory_limit=6G'
      v2 '350000 100000' v2 6979321856 'cpu_count=4,memory_limit=6G'
      v2 '50000 100000'  v2 6979321856 'cpu_count=1,memory_limit=6G'
      v1 '300000 100000' v1 4294967296 'cpu_count=3,memory_limit=4G'
      v2 '400000 100000' v1 4294967296 'cpu_count=4,memory_limit=4G'
      v1 '300000 100000' v2 6442450944 'cpu_count=3,memory_limit=6G'
      none ''            v2 536870912  'memory_limit=1G'
      v2 '400000 100000' v2 max        'cpu_count=4'
      v1 '-1 100000'     v1 6442450944 'memory_limit=6G'
    End
    It "applies only the valid limits for CPU $1 ($2) and memory $3 ($4)"
      write_limits "$1" "$2" "$3" "$4"
      When call start_observer_with_exsting_configs
      The status should be success
      The output should include "Applying container resource configs on recovery: $5"
      The contents of file "$work/argc" should eq 2
      The contents of file "$work/optstr" should eq "$5"
    End
  End

  Context "unlimited, invalid or missing limits"
    Parameters
      v2 'max 100000' max
      v1 '-1 100000' 9223372036854771712
      v1 '-1 100000' 18446744073709551615
      v2 '0800 100000' 0800
      v2 '0 100000' 0
      v2 '400000 0' 0
      missing '' ''
    End
    It "starts without arguments for $1 CPU ($2) and memory ($3)"
      if [ "$1" != missing ]; then
        write_limits "$1" "$2" "$1" "$3"
      fi
      When call start_observer_with_exsting_configs
      The status should be success
      The output should not include "Applying container resource configs"
      The contents of file "$work/argc" should eq 0
      The file "$work/optstr" should be empty file
    End
  End

  Context "unavailable observer binary"
    Parameters:value missing non-executable
    It "fails when the binary is $1"
      if [ "$1" = missing ]; then
        rm "$OB_OBSERVER_BIN"
      else
        chmod -x "$OB_OBSERVER_BIN"
      fi
      When run start_observer_with_exsting_configs
      The status should eq 1
      The stderr should include "FATAL: observer binary not found"
    End
  End
End
