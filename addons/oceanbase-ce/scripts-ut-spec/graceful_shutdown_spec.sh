# shellcheck shell=bash

Describe "OceanBase CE graceful shutdown"
  setup() {
    work=$(mktemp -d)
    export work OB_HOME_DIR="$work" OB_PROC_ROOT="$work/proc" OB_READY_FLAG_FILE="$work/ready"
    export OB_SUPERVISE_INTERVAL_SEC=30 OB_PID_CAPTURE_TIMEOUT_SEC=0 OBSERVER_PID=""
    mkdir "$OB_PROC_ROOT"
    sed '/^source /d' ../scripts/entrypoint.sh > "$work/entrypoint.sh"
  }
  cleanup() { rm -rf "$work"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  # Each mock runs in a fresh Bash so its PID is the one in our fake /proc.
  mock_observer() {
    # shellcheck disable=SC2329
    on_usr1() {
      echo USR1 >> "$work/received"
      [ "$scenario" != timeout ] || return 0
      if [ "$scenario" = repeated ]; then
        read -r target _ < "$work/waiting"
        kill -s TERM "$target" && kill -s INT "$target" || exit 1
        sleep 0.4
      fi
      echo "State: Z" > "$OB_PROC_ROOT/$$/status"
      exit 0
    }
    trap on_usr1 USR1
    mkdir "$OB_PROC_ROOT/$$"
    echo observer > "$OB_PROC_ROOT/$$/comm"
    echo "State: S" > "$OB_PROC_ROOT/$$/status"
    while true; do sleep 0.02; done
  }

  # shellcheck disable=SC2329
  run_entrypoint() {
    # shellcheck disable=SC1091
    source ../scripts/utils.sh >/dev/null
    pidof() { echo "${pids:-}"; }
    is_recovering() { echo False; }
    adjust_ob_cluster_ip_feat() { :; }
    prepare_dirs() { :; }
    start_observer() {
      if [ "$scenario" = absent ]; then
        create_ready_flag
        interruptible_sleep 30
      fi
    }
    probe_tcp_port() {
      if [ "$scenario" = startup ]; then
        create_ready_flag
        return 1
      fi
      return 0
    }
    export ORDINAL_INDEX=1 ZONE_COUNT=3

    # Record readiness at send time, before the receiver can be scheduled.
    kill() {
      if [ "$1" = -s ] && [ "$2" = USR1 ]; then
        if [ -f "$OB_READY_FLAG_FILE" ]; then echo ready >> "$work/sent"; fi
        echo "$3" >> "$work/sent"
      fi
      builtin kill "$@"
    }
    sleep() {
      case "$1" in
        10|30)
          # Fail fast on a foreground sleep regression. exec preserves the sleeper PID.
          [ "$BASH_SUBSHELL" -gt 0 ] || exit 2
          # shellcheck disable=SC2016
          exec "$BASH" -c 'echo "$1 $$" > "$work/waiting"; exec sleep "$2"' _ "$$" "$1"
          ;;
        *) command sleep "$1" ;;
      esac
    }
    # shellcheck source=/dev/null
    source "$work/entrypoint.sh"
  }

  signal_entrypoint() {
    local target sleeper
    until [ -s "$work/waiting" ]; do sleep 0.01; done
    read -r target sleeper < "$work/waiting"
    if [ -f "$OB_READY_FLAG_FILE" ]; then touch "$work/signalled"; fi
    kill -s "$1" "$target" || return 1
    # The 10s/30s sleep must be gone and shutdown underway within 800ms.
    sleep 0.8
    if kill -0 "$sleeper" 2>/dev/null; then
      kill "$sleeper"
      return 1
    fi
    if [ "$scenario" = absent ]; then
      ! kill -0 "$target" 2>/dev/null
    else
      [ -s "$work/sent" ]
    fi
  }

  run_shutdown() {
    local sender status
    export scenario="$1" pids=""
    if [ "$scenario" != absent ]; then
      "$BASH" -c "$(declare -f mock_observer); mock_observer" </dev/null >/dev/null 2>&1 &
      pids=$!
      until [ -s "$OB_PROC_ROOT/$pids/status" ]; do
        kill -0 "$pids" 2>/dev/null || return 2
        sleep 0.01
      done
    fi
    # Background Bash ignores INT. Run the entrypoint in the foreground instead.
    signal_entrypoint "$2" </dev/null >/dev/null 2>&1 &
    sender=$!
    status=0
    "$BASH" -c "$(declare -f run_entrypoint); run_entrypoint" || status=$?
    if [ -n "$pids" ]; then
      kill "$pids" 2>/dev/null || true
      wait "$pids" 2>/dev/null || true
    fi
    if [ ! -s "$work/waiting" ]; then kill "$sender" 2>/dev/null || true; fi
    wait "$sender" 2>/dev/null || status=2
    return "$status"
  }

  Context "supervised sleeps"
    Parameters
      running TERM
      running INT
      startup TERM
      repeated TERM
    End
    It "interrupts $1 on $2 and notifies observer once after removing readiness"
      When run run_shutdown "$1" "$2"
      The status should be success
      The stderr should be blank
      The file "$OB_READY_FLAG_FILE" should not be exist
      The contents of file "$work/received" should eq USR1
      The contents of file "$work/sent" should eq "$(basename "$OB_PROC_ROOT"/*)"
      The output should include "exited gracefully"
      The file "$work/signalled" should be exist
      The contents of file "$OB_PROC_ROOT"/*/status should eq "State: Z"
      if [ "$1" = startup ]; then
        The output should include "observer on this node is not ready"
        The output should not include "Bootstrap successfully"
        The output should not include "Cluster starts successfully"
      else
        The output should include "Cluster starts successfully"
      fi
    End
  End

  It "exits cleanly without USR1 before observer starts"
    When run run_shutdown absent TERM
    The status should be success
    The stderr should be blank
    The output should include "no active observer process, exiting"
    The file "$OB_READY_FLAG_FILE" should not be exist
    The file "$work/signalled" should be exist
    The file "$work/sent" should not be exist
  End

  It "reports a timeout when observer does not exit after USR1"
    export OB_SHUTDOWN_TIMEOUT_SEC=1
    When run run_shutdown timeout TERM
    The status should eq 1
    The file "$work/signalled" should be exist
    The output should include "sending SIGUSR1"
    The stderr should include "ERROR: observer (pid=$(basename "$OB_PROC_ROOT"/*)) did not exit within 1s after SIGUSR1"
    The file "$OB_READY_FLAG_FILE" should not be exist
    The contents of file "$work/received" should eq USR1
  End

  It "leaves metrics signal handlers and working directory untouched"
    load_utils() (
      local script="$PWD/../scripts/utils.sh"
      mkdir "$work/metrics" && cd "$work/metrics" || return
      export OB_READY_FLAG_FILE="$PWD/ready"
      # shellcheck disable=SC1090
      source "$script" >/dev/null || return
      trap -p TERM INT
      ls -A
    )
    When call load_utils
    The status should be success
    The output should be blank
  End

  It "avoids bare return in the shutdown trap call chain on Bash 4.4"
    find_bare_returns() (
      local defs
      # shellcheck disable=SC1091
      source ../scripts/utils.sh >/dev/null || return 2
      defs=$(declare -f handle_shutdown_signal remove_ready_flag is_observer_alive \
        capture_observer_pid is_observer_pid_alive) || return 2
      grep -E '(^|[[:space:];])return([[:space:]]*;|$)' <<< "$defs"
    )
    When call find_bare_returns
    The status should eq 1
    The output should be blank
  End

  It "returns exact PID liveness statuses inside a TERM trap interrupting wait"
    # Expand variables in the foreground child Bash.
    # shellcheck disable=SC2016
    When run "$BASH" -c '
      source ../scripts/utils.sh >/dev/null || exit 1
      true &
      dead_pid=$!
      wait "$dead_pid"
      mkdir "$OB_PROC_ROOT/$$"
      echo observer > "$OB_PROC_ROOT/$$/comm"

      check_pids() {
        interrupted=$?
        [ "$interrupted" -ne 0 ] || return 1
        echo "State: S" > "$OB_PROC_ROOT/$$/status"
        is_observer_pid_alive "$$"
        echo "sleeping=$?"
        echo "State: Z" > "$OB_PROC_ROOT/$$/status"
        is_observer_pid_alive "$$"
        echo "zombie=$?"
        OB_PROC_ROOT="$work/no-proc"
        is_observer_pid_alive "$$"
        echo "live=$?"
        is_observer_pid_alive "$dead_pid"
        echo "dead=$?"
      }

      trap check_pids TERM
      sleep 5 </dev/null >/dev/null 2>&1 &
      sleeper=$!
      (sleep 0.1; kill -TERM "$$") </dev/null >/dev/null 2>&1 &
      sender=$!
      wait "$sleeper"
      kill "$sleeper" 2>/dev/null
      wait "$sleeper" 2>/dev/null
      wait "$sender"
    '
    The status should be success
    The output should eq "sleeping=0
zombie=1
live=0
dead=1"
  End

  It "defaults to a 125s observer shutdown timeout"
    # shellcheck disable=SC2016
    When run "$BASH" -c '
      unset OB_SHUTDOWN_TIMEOUT_SEC
      source ../scripts/utils.sh >/dev/null
      echo "$OB_SHUTDOWN_TIMEOUT_SEC"
    '
    The status should be success
    The output should eq 125
  End

  It "falls back to 125s for a non-numeric observer shutdown timeout"
    export OB_SHUTDOWN_TIMEOUT_SEC=invalid
    When run "$BASH" -c '
      source ../scripts/utils.sh >/dev/null
      is_observer_alive() { return 0; }
      kill() { :; }
      sleep() { :; }
      handle_shutdown_signal
    '
    The status should eq 1
    The output should include "sending SIGUSR1"
    The stderr should include "did not exit within 125s after SIGUSR1"
  End

  Context "metrics shutdown"
    prepare_metrics() {
      export POD_NAME=obce-0 INITIAL_DELAY=0
      # shellcheck disable=SC2016
      sed -e 's|/scripts/utils.sh|../scripts/utils.sh|' \
          -e 's|/kb_tools/obtools|true|' \
          -e 's|/home/admin/obagent/bin/|"$work"/|g' ../scripts/setupmetrics.sh > "$work/setupmetrics.sh"
      cat > "$work/ob_agentctl" <<'EOF'
#!/usr/bin/env bash
echo "$1 $2" > "$work/config"
EOF
      cat > "$work/ob_monagent" <<'EOF'
#!/usr/bin/env python3
import os, signal, sys
print("monagent started")
assert os.getpid() == int(os.environ["METRICS_PID"])
assert sys.argv[1:] == ["-c", "/home/admin/obagent/conf/monagent.yaml"]
for sig in (signal.SIGTERM, signal.SIGINT):
    assert signal.getsignal(sig) != signal.SIG_IGN
EOF
      chmod +x "$work/ob_agentctl" "$work/ob_monagent"
    }
    BeforeEach 'prepare_metrics'

    It "exits cleanly on TERM during the initial delay without starting monagent"
      # shellcheck disable=SC2016
      When run "$BASH" -c '
        sleep() { kill -TERM "$$"; }
        source "$work/setupmetrics.sh"
      '
      The status should be success
      The output should include "Waiting for observer"
      The output should not include "monagent started"
      The file "$work/config" should not be exist
    End

    It "execs monagent after configuration without ignoring TERM or INT"
      # Run in the foreground so Bash does not inherit an ignored INT.
      # shellcheck disable=SC2016
      When run "$BASH" -c '
        export METRICS_PID=$$
        source "$work/setupmetrics.sh"
      '
      The status should be success
      The contents of file "$work/config" should eq "config -u"
      The output should include "monagent started"
    End
  End

  It "renders a 120s Pod grace period with immutable checks enabled"
    check_grace_period() {
      local rendered
      if ! compgen -G '../charts/kblib-*.tgz' >/dev/null; then
        helm dependency build --skip-refresh .. >/dev/null || return 1
      fi
      rendered=$(helm template obce ..) || return 1
      ruby -ryaml -e '
        definitions = YAML.load_stream(STDIN.read).compact.select { |d| d["kind"] == "ComponentDefinition" }
        abort "expected one ComponentDefinition" unless definitions.length == 1
        definition = definitions.first
        abort "expected a 120s grace period" unless definition.dig("spec", "runtime", "terminationGracePeriodSeconds").eql?(120)
        abort "immutable checks skipped" if definition.dig("metadata", "annotations").to_h.key?("apps.kubeblocks.io/skip-immutable-check")
      ' <<< "$rendered"
    }
    When call check_grace_period
    The status should be success
  End
End
