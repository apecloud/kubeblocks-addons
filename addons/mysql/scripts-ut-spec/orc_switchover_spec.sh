# shellcheck shell=bash
# Empty strings in ShellSpec Parameters are test inputs.
# shellcheck disable=SC2286

Describe 'ORC switchover'
  setup() {
    fixture=$(mktemp -d)
    export CALLS="$fixture/calls" PATH="$fixture:$PATH"
    export KB_SWITCHOVER_ROLE=primary KB_SWITCHOVER_CURRENT_NAME=mysql-0
    export KB_SWITCHOVER_CANDIDATE_NAME='' CLUSTER_NAME=business
    export MASTER=mysql-0:3306 MASTER_RC=0 LIST_RC=0 TAKEOVER_RC=0
    export INSTANCES=$'mysql-0:3306\nmysql-1:3306' MASTER_WARNING='' WARNING=''
    : > "$CALLS"
    sed -e 's|/kubeblocks/orchestrator-client|client|g' \
        -e 's|/scripts/orchestrator-client|client|g' ../scripts/orc-switchover.sh > "$fixture/action"
    printf '#!/bin/sh\nexit 0\n' > "$fixture/sleep"
    cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
echo "$2" >> "$CALLS"
case "$2" in
  which-cluster-master)
    [[ -z "$MASTER_WARNING" ]] || echo "$MASTER_WARNING" >&2
    echo "$MASTER"
    exit "$MASTER_RC" ;;
  which-cluster-instances)
    [[ -z "$WARNING" ]] || echo "$WARNING" >&2
    [[ -z "$INSTANCES" ]] || echo "$INSTANCES"
    exit "$LIST_RC" ;;
  graceful-master-takeover-auto) exit "$TAKEOVER_RC" ;;
  set-cluster-alias) exit 0 ;;
  *) exit 99 ;;
esac
CLIENT
    chmod +x "$fixture/client" "$fixture/sleep"
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  Describe 'master lookup'
    Parameters
      # No usable master may trigger alias repair.
      '' 0
      '  ' 0
      'null' 0
      'null:3306' 0
      ':3306' 0
      'mysql-1:3306' 7
    End
    It 'fails before alias repair or takeover for an unknown master'
      MASTER=$1 MASTER_RC=$2
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'master'
      The contents of file "$CALLS" should equal 'which-cluster-master'
    End
  End

  Describe 'instance list'
    Parameters
      0 '' ''
      0 '   ' ''
      7 '' 'lookup failed'
      7 'mysql-0:3306' ''
      # The client prints one :null per missing instance key.
      0 ':null' ''
      0 $':null\n:null' ''
      0 $'mysql-0:3306\nnull:3306' ''
      0 'mysql-0:unknown' ''
    End
    It 'fails before takeover for a failed query or invalid member list'
      LIST_RC=$1 INSTANCES=$2 WARNING=$3
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'instance'
      The contents of file "$CALLS" should equal $'which-cluster-master\nwhich-cluster-instances'
    End
  End

  Describe 'instance count'
    Parameters
      2 ''
      2 '2'
      0 'not-a-number'
    End
    It 'fails before takeover if the count command fails or returns invalid output'
      printf '#!/bin/sh\necho "%s"\nexit %s\n' "$2" "$1" > "$fixture/awk"
      chmod +x "$fixture/awk"
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'instance'
      The contents of file "$CALLS" should equal $'which-cluster-master\nwhich-cluster-instances'
    End
  End

  It 'skips a single instance even with blank lines and stderr warnings'
    INSTANCES=$' \nmysql-0:3306\n\t' MASTER_WARNING='master warning' WARNING='client warning'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Only one instance'
    The stderr should include 'client warning'
    The contents of file "$CALLS" should equal $'which-cluster-master\nwhich-cluster-instances'
  End

  It 'takes over a multi-instance topology then persists the alias'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'auto-selected candidate'
    The contents of file "$CALLS" should equal $'which-cluster-master\nwhich-cluster-instances\ngraceful-master-takeover-auto\nset-cluster-alias'
  End

  It 'repairs only the alias when the master already changed'
    MASTER=mysql-1:3306
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'not the master'
    The contents of file "$CALLS" should equal $'which-cluster-master\nset-cluster-alias'
  End

  It 'skips a non-primary role without calling Orchestrator'
    KB_SWITCHOVER_ROLE=secondary
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'non-primary'
    The contents of file "$CALLS" should be blank
  End

  It 'reports the takeover exit code and leaves the alias alone on failure'
    TAKEOVER_RC=19
    When run bash "$fixture/action"
    The status should be failure
    The stdout should include 'switchover'
    The stderr should include 'exit code 19'
    The contents of file "$CALLS" should equal $'which-cluster-master\nwhich-cluster-instances\ngraceful-master-takeover-auto'
  End
End
