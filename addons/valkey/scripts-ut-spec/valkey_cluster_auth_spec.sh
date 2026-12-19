# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Cluster CLI credentials"
  Include ../cluster-scripts/check-role.sh
  Include ../cluster-scripts/ready.sh
  Include ../cluster-scripts/roster.sh
  Include ../cluster-scripts/manage.sh

  setup_cli() {
    sandbox=$(mktemp -d)
    old_path=$PATH
    export PATH="$sandbox:$PATH"
    export AUTH_LOG="$sandbox/calls"
    export EXPECTED_AUTH="probe-$RANDOM-$RANDOM"
    VALKEY_DEFAULT_PASSWORD=$EXPECTED_AUTH
    SERVICE_PORT=6379
    unset VALKEYCLI_AUTH
    # External commands inspect their actual argv, including the timeout
    # parent. Only the result of the check may appear in the test log.
    cat > "$sandbox/valkey-cli" <<'CLI'
#!/bin/bash
case " $* " in
  *" -a "*|*" --pass "*|*"$EXPECTED_AUTH"*) echo unsafe >> "$AUTH_LOG"; exit 99 ;;
esac
[ "$VALKEYCLI_AUTH" = "$EXPECTED_AUTH" ] || exit 98
if [ "${0##*/}" = timeout ]; then
  echo timeout >> "$AUTH_LOG"
  [ "$1" = 5 ] || exit 97
  shift
  exec "$@"
fi
if [ -n "$FAIL_CLI" ]; then
  echo failed >> "$AUTH_LOG"
  echo "diagnostic $VALKEYCLI_AUTH" >&2
  exit 1
fi
case " $* " in
  *" --cluster check "*) echo cluster >> "$AUTH_LOG"; echo healthy ;;
  *" CLUSTER NODES "*) echo nodes >> "$AUTH_LOG"; echo "a addr myself,master - 0 0 42 connected 1" ;;
  *" PING "*) echo ping >> "$AUTH_LOG"; echo PONG ;;
  *) exit 96 ;;
esac
CLI
    chmod +x "$sandbox/valkey-cli"
    cp "$sandbox/valkey-cli" "$sandbox/timeout"
  }
  cleanup_cli() {
    PATH=$old_path
    rm -rf "$sandbox"
    unset AUTH_LOG EXPECTED_AUTH FAIL_CLI
  }
  Before "setup_cli"
  After "cleanup_cli"

  It "authenticates probe, readiness, timeout child and cluster manager by environment"
    exercise_calls() {
      probe_cluster_role && echo
      check_ready && command_on a-0.h PING && cluster_cli check a-0.h:6379
    }
    When call exercise_calls
    The status should be success
    The stdout should eq "primary 42
PONG
healthy"
    The stderr should eq ""
    The contents of file "$AUTH_LOG" should eq "nodes
ping
nodes
timeout
ping
cluster"
  End

  It "keeps credentials out of failure diagnostics and traces"
    export FAIL_CLI=1
    fail_calls() {
      set -x
      probe_cluster_role && return 1
      check_ready && return 1
      command_on a-0.h PING && return 1
      set -x
      repair_open_slots a-0.h && return 1
      cluster_cli check a-0.h:6379 && return 1
      set +x
      return 0
    }
    When call fail_calls
    The status should be success
    The stdout should eq ""
    The stderr should include "action=roleProbe phase=query"
    The stderr should include "action=readiness phase=ping"
    The stderr should include "phase=check retry_safe=yes"
    The stderr should not include "$EXPECTED_AUTH"
    The contents of file "$AUTH_LOG" should eq "failed
failed
timeout
failed
failed
failed"
  End

  It "refuses to invoke a CLI without the shared password"
    unset VALKEY_DEFAULT_PASSWORD
    missing_password() {
      probe_cluster_role && return 1
      command_on a-0.h PING && return 1
      cluster_cli check a-0.h:6379 && return 1
      return 0
    }
    When call missing_password
    The status should be success
    The stdout should eq ""
    The stderr should include "phase="
    The file "$AUTH_LOG" should not be exist
  End
End
