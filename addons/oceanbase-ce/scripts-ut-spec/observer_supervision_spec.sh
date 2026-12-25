# shellcheck shell=bash

Describe "OceanBase CE observer supervision"
  # The sourced scripts call these stubs.
  # shellcheck disable=SC2329
  setup() {
    work=$(mktemp -d)
    export OB_HOME_DIR="$work" OB_PROC_ROOT="$work/proc" OB_READY_FLAG_FILE="$work/ready"
    export OB_PID_CAPTURE_TIMEOUT_SEC=0 OBSERVER_PID="" OB_COMPONENT_NAME=ob
    export POD_NAME=ob-1 OB_POD_LIST=ob-0
    mkdir -p "$work/run" "$OB_PROC_ROOT/42"
    echo " 42 " > "$work/run/observer.pid"
    echo observer > "$OB_PROC_ROOT/42/comm"
    echo "State: S (sleeping)" > "$OB_PROC_ROOT/42/status"
    pidof() { echo "${pids:-}"; }
    # shellcheck disable=SC1091
    source ../scripts/utils.sh >/dev/null
    sed '/^source /d' ../scripts/bootstrap.sh > "$work/bootstrap.sh"
    # shellcheck source=/dev/null
    source "$work/bootstrap.sh" >/dev/null
  }
  cleanup() { rm -rf "$work"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  It "captures a live observer from the pidfile even with a zero timeout"
    When call capture_observer_pid
    The status should be success
    The variable OBSERVER_PID should eq 42
  End

  Context "process states"
    Parameters:value Z X x ''
    It "rejects a dead or missing State ($1) without losing supervision"
      OBSERVER_PID=42
      echo "State: $1" > "$OB_PROC_ROOT/42/status"
      When call is_observer_alive
      The status should eq 1
      The variable OBSERVER_PID should eq 42
    End
  End

  It "rescans pidof when another process reuses the recorded PID"
    OBSERVER_PID=42
    cp -R "$OB_PROC_ROOT/42" "$OB_PROC_ROOT/43"
    echo sleep > "$OB_PROC_ROOT/42/comm"
    export pids="42 43"
    When call is_observer_alive
    The status should be success
    The variable OBSERVER_PID should eq 43
  End

  It "times out if no candidate belongs to observer"
    echo sleep > "$OB_PROC_ROOT/42/comm"
    When call capture_observer_pid
    The status should eq 1
  End

  # shellcheck disable=SC2329
  run_stage() {
    local scenario="$2" sql_calls=0
    OBSERVER_PID=42
    create_ready_flag && [ -f "$OB_READY_FLAG_FILE" ] || exit 2
    getent() { [ "$scenario" != dns ] && echo 127.0.0.1; }
    probe_tcp_port() { [ "$scenario" != port ]; }
    mock_sql() {
      [ "$scenario" != port ] || exit 2
      sql_calls=$((sql_calls + 1))
      if [ "$scenario" = "sql-$sql_calls" ]; then
        echo "ERROR 2013 (HY000): Lost connection to MySQL server during query" >&2
        echo "State: Z" > "$OB_PROC_ROOT/42/status"
        return 1
      fi
      echo ACTIVE
    }
    conn_remote() { mock_sql; }
    conn_local_obdb() { mock_sql; }
    conn_local_wo_passwd() {
      [ "$scenario" != bootstrap-failure ] && return 0
      echo "SQL client failure" >&2
      return 1
    }
    sleep() {
      [ "$1" = 2 ] && [ ! -f "$work/slept" ] || exit 2
      touch "$work/slept"
      echo "State: Z" > "$OB_PROC_ROOT/42/status"
    }
    "$1"
  }

  Context "failure paths"
    Parameters
      wait_for_observer_ready port
      bootstrap_obcluster port
      bootstrap_obcluster bootstrap-failure
      bootstrap_obcluster after-bootstrap
      bootstrap_obcluster dns
      add_server port
      add_server sql-1
      add_server sql-2
      add_server sql-3
      add_server sql-4
      wait_for_observer_active sql-1
      wait_for_observer_active sql-2
      wait_for_observer_to_term running
    End
    It "clears readiness and exits once during $1 ($2)"
      When run run_stage "$1" "$2"
      The status should eq 1
      The file "$OB_READY_FLAG_FILE" should not be exist
      The stderr should include "ERROR: observer exited or failed during stage [$1]; check /home/admin/workdir/log/observer.log.wf for details"
      The output should not include "Add the server to zone successfully"
      case "$2" in
        sql-*)
          The stderr should include "ERROR 2013 (HY000): Lost connection to MySQL server during query"
          ;;
        bootstrap-failure)
          The stderr should include "SQL client failure"
          ;;
      esac
    End
  End

  # shellcheck disable=SC2329
  run_first_rs() {
    local fail_sql="$1"
    export ORDINAL_INDEX=0 POD_NAME=ob-0
    is_recovering() { echo False; }
    adjust_ob_cluster_ip_feat() { :; }
    prepare_dirs() { :; }
    start_observer() { :; }
    getent() { echo 127.0.0.1; }
    probe_tcp_port() { return 0; }
    sleep() { :; }
    wait_for_observer_to_term() { exit 2; }
    conn_local_wo_passwd() {
      [[ "$1" == "$fail_sql"* ]] || return 0
      [ -f "$OB_READY_FLAG_FILE" ] || exit 2
      echo "State: Z" > "$OB_PROC_ROOT/42/status"
      echo "SQL client failure during $fail_sql" >&2
      return 1
    }
    sed '/^source /d' ../scripts/entrypoint.sh > "$work/entrypoint.sh"
    # shellcheck source=/dev/null
    source "$work/entrypoint.sh"
  }

  Context "first RS bootstrap"
    Parameters:value SELECT "ALTER USER"
    It "aborts before reporting success if observer dies during $1"
      When run run_first_rs "$1"
      The status should eq 1
      The file "$OB_READY_FLAG_FILE" should not be exist
      The stderr should include "SQL client failure during $1"
      The stderr should include "ERROR: observer exited or failed during stage [bootstrap_obcluster]; check /home/admin/workdir/log/observer.log.wf for details"
      The output should include "Choose the first RS to bootstrap cluster"
      The output should not include "Bootstrap successfully"
      The output should not include "Cluster starts successfully"
      if [ "$1" = SELECT ]; then
        The output should not include "update root password"
      fi
    End
  End

  # These stubs are called indirectly by add_server.
  # shellcheck disable=SC2329
  join_slow_peer() {
    OBSERVER_PID=42
    getent() { echo 127.0.0.1; }
    sleep() { printf '%s ' "$1" >> "$work/calls"; }
    probe_tcp_port() {
      printf 'probe ' >> "$work/calls"
      if [ ! -f "$work/retry" ]; then
        touch "$work/retry"
        return 1
      fi
    }
    conn_remote() { printf 'sql ' >> "$work/calls"; echo ACTIVE; }
    add_server
  }

  It "retries a slow peer and probes before each of the four remote calls"
    When run join_slow_peer
    The status should be success
    The output should include "Add the server to zone successfully"
    The contents of file "$work/calls" should eq "probe 2 2 2 2 2 probe sql probe sql probe sql probe sql "
  End

  It "keeps the five-second DNS retry before observer starts"
    getent() {
      printf '%s ' "$1" >> "$work/getent_args"
      [ -f "$work/slept" ] && printf '127.0.0.1 STREAM ob-1\n127.0.0.2 STREAM ob-1\n'
    }
    sleep() { [ "$1" = 5 ] || exit 2; touch "$work/slept"; }
    When call get_pod_ip "$POD_NAME"
    The status should be success
    The output should eq 127.0.0.1
    The file "$work/slept" should be exist
    The contents of file "$work/getent_args" should eq "ahostsv4 ahostsv4 "
  End

  It "passes the timeout and separate host and port arguments to the probe"
    timeout() { echo "$1 $2 $3 ${6} ${7}" > "$work/probe"; }
    When call probe_tcp_port ob-0 2881
    The status should be success
    The contents of file "$work/probe" should eq "3 bash -c ob-0 2881"
  End

  It "leaves the metrics sidecar working directory untouched when sourcing utils"
    load_utils() (
      local script="$PWD/../scripts/utils.sh"
      mkdir "$work/metrics" && cd "$work/metrics" || return
      export OB_READY_FLAG_FILE="$PWD/ready"
      # shellcheck disable=SC1090
      source "$script" >/dev/null || return
      ls -A
    )
    When call load_utils
    The status should be success
    The output should be blank
  End
End
