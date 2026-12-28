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
    topology="a a-0.h master - 1 1 1 0
b b-0.h master - 0 1 0 0"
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
  *" -t 2 --cluster create "*) echo cluster >> "$AUTH_LOG"; echo OK ;;
  *" -h a-0.h "*" CLUSTER MEET 10.0.0.2 6379 16379 "*) echo meet >> "$AUTH_LOG"; echo OK ;;
  *" CLUSTER MIGRATESLOTS "*)
    echo migrate >> "$AUTH_LOG"
    case "$REPLY_MODE" in
      reject) echo "ERR $VALKEYCLI_AUTH"; exit 1 ;;
      slow) echo OK ;;
      *) touch "$AUTH_LOG.done"; echo OK ;;
    esac ;;
  *" CLUSTER GETSLOTMIGRATIONS "*)
    echo jobs >> "$AUTH_LOG"
    printf 'name\n1\ntarget_node\nb\nstate\nfailed\nmessage\n%s\n' "$VALKEYCLI_AUTH" ;;
  *" -h b-0.h "*" CLUSTER NODES "*)
    echo target >> "$AUTH_LOG"; echo "b b-0.h myself,master - 0 0 42 connected" ;;
  *" -h a-0.h "*" CLUSTER NODES "*)
    echo source >> "$AUTH_LOG"
    if [ -f "$AUTH_LOG.done" ]; then
      echo "a a-0.h myself,master - 0 0 42 connected"
      echo "b b-0.h master - 0 0 42 connected 1"
    else
      echo "a a-0.h myself,master - 0 0 42 connected 1"
    fi ;;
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
    unset AUTH_LOG EXPECTED_AUTH FAIL_CLI REPLY_MODE
  }
  Before "setup_cli"
  After "cleanup_cli"

  migrate_one() {
    migrate_to_plan a-0.h "$topology" a-0.h a "1 1 b" "$SECONDS"
  }

  It "authenticates probe, readiness, timeout child and cluster manager by environment"
    exercise_calls() {
      probe_cluster_role && echo
      check_ready && command_on a-0.h PING && command_ok a-0.h CLUSTER MEET 10.0.0.2 6379 16379 &&
        cluster_cli create a-0.h:6379 b-0.h:6379 c-0.h:6379 --cluster-yes && migrate_one
    }
    When call exercise_calls
    The status should be success
    The stdout should eq "primary 42
PONG
OK"
    The stderr should eq ""
    The contents of file "$AUTH_LOG" should eq "nodes
ping
nodes
timeout
ping
timeout
meet
cluster
timeout
source
timeout
target
timeout
migrate
timeout
source"
  End

  It "keeps credentials out of failure diagnostics and traces"
    export FAIL_CLI=1
    fail_calls() {
      set -x
      probe_cluster_role && return 1
      check_ready && return 1
      command_on a-0.h PING && return 1
      set -x
      migrate_one && return 1
      cluster_cli create a-0.h:6379 b-0.h:6379 c-0.h:6379 --cluster-yes && return 1
      set +x
      return 0
    }
    When call fail_calls
    The status should be success
    The stdout should eq ""
    The stderr should include "action=roleProbe phase=query"
    The stderr should include "action=readiness phase=ping"
    The stderr should include "phase=migrate-read retry_safe=yes"
    The stderr should not include "$EXPECTED_AUTH"
    The contents of file "$AUTH_LOG" should eq "failed
failed
timeout
failed
timeout
failed
failed"
  End

  Context "engine errors"
    Parameters
      reject migrate-start
      slow progress
    End
    It "keeps replies and job diagnostics out of traces on $2"
      export REPLY_MODE=$1
      traced_migration() {
        set -x
        migrate_one
      }
      When call traced_migration
      The status should be failure
      The stdout should eq ""
      The stderr should include "phase=$2 retry_safe=yes"
      The stderr should not include "$EXPECTED_AUTH"
      The contents of file "$AUTH_LOG" should include "migrate"
      The contents of file "$AUTH_LOG" should not include "unsafe"
    End
  End

  It "refuses to invoke a CLI without the shared password"
    unset VALKEY_DEFAULT_PASSWORD
    missing_password() {
      probe_cluster_role && return 1
      command_on a-0.h PING && return 1
      migrate_one && return 1
      cluster_cli create a-0.h:6379 b-0.h:6379 c-0.h:6379 --cluster-yes && return 1
      return 0
    }
    When call missing_password
    The status should be success
    The stdout should eq ""
    The stderr should include "phase=migrate-read retry_safe=yes"
    The file "$AUTH_LOG" should not be exist
  End
End
