# shellcheck shell=bash

Describe "MariaDB single-shot XA recovery"
  entrypoint=../scripts/replication-entrypoint.sh
  setup() {
    DATA_DIR=$(mktemp -d)
    POD_NAME=mariadb-1
    SERVICE_ID=2
    prefix="$DATA_DIR/binlog/$POD_NAME-bin"
    binlog="$prefix.000002"
    mkdir -p "$DATA_DIR"/{mysql,binlog,log,tmp}
    touch "$prefix.state"
    printf './old.000001\n./%s\r\n\n' "${binlog##*/}" > "$prefix.index"
    # 128 bytes, with bit zero clear in the FDE flags at offset 21.
    printf '%021d\002%0106d' 0 0 > "$binlog"
    unset XA_HEURISTIC_ATTEMPTED_MARKER
    attempted="$DATA_DIR/.mariadb-xa-heuristic-attempted"
    XA_PROBE_OUT_FILE="$DATA_DIR/tmp/probe"
    XA_RECOVER_OUT_FILE="$DATA_DIR/tmp/recover"
    probe="Found 12 prepared transactions! You have to start server with --tc-heuristic-recover switch"
    recovery="Heuristic crash recovery mode
Please restart without --tc-heuristic-recover
Can't init tc log"
    header="#261222 12:34:56 server id 2  end_log_pos"
    crc_stop="$header 128 CRC32 0xDEadbeef  Stop"
    tail23="$crc_stop"
    tail19="$header 128  Stop"
    eval "$(sed -n '
      /^verify_clean_binlog_close_for_xa_commit_o1() {$/,/^}$/p
      /^recover_prepared_xa_on_startup_exit_once() {$/,/^}$/p
    ' "$entrypoint")"
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach setup
  AfterEach cleanup

  # Only the two fixed tail positions are valid. Real CLI output has a footer.
  mariadb-binlog() {
    echo "$3" >> "$DATA_DIR/seeks"
    [ "$1 $2" = "--no-defaults --verify-binlog-checksum" ] && [ "$4" = "$binlog" ] || return 2
    case "$3" in
      --start-position=105) echo "$tail23" ;;
      --start-position=109) echo "$tail19" ;;
      *) return 2 ;;
    esac
    echo "# End of log file"
    echo "DELIMITER ;"
    echo "${warning:-}" >&2
    return "${binlog_rc:-0}"
  }

  It "checks only the CRC32 tail of the last nonempty index entry"
    When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
    The status should be success
    The contents of file "$DATA_DIR/seeks" should equal "--start-position=105"
  End

  It "accepts a datadir-relative path and retries the 19-byte NONE tail"
    echo "./binlog/${binlog##*/}" > "$prefix.index"
    tail23="$header 64  Start: binlog v 4"
    When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
    The status should be success
    The contents of file "$DATA_DIR/seeks" should equal "--start-position=105
--start-position=109"
  End

  It "supports an absolute binlog path"
    echo "$binlog" > "$prefix.index"
    When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
    The status should be success
  End

  verify_without_mariadb_binlog() (
    # Hide any locally installed clients, keeping only the file utilities.
    for tool in awk stat od; do ln -s "$(command -v "$tool")" "$DATA_DIR/$tool"; done
    unset -f mariadb-binlog
    if [ "$1" = legacy ]; then
      mysqlbinlog() { echo "$crc_stop"; }
    fi
    PATH=$DATA_DIR verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
  )

  It "uses mysqlbinlog if only the legacy client is available"
    When call verify_without_mariadb_binlog legacy
    The status should be success
  End

  It "fails closed without either client"
    When call verify_without_mariadb_binlog missing
    The status should equal 1
  End

  Context "disk evidence"
    Parameters
      "missing index"
      "empty index"
      "missing state"
      "missing binlog"
      "27 bytes"
      "in use"
    End
    It "does not invoke the CLI for $1"
      case "$1" in
        "missing index") rm "$prefix.index" ;;
        "empty index") printf '\r\n\n' > "$prefix.index" ;;
        "missing state") rm "$prefix.state" ;;
        "missing binlog") rm "$binlog" ;;
        "27 bytes") printf '%027d' 0 > "$binlog" ;;
        "in use") printf '%021d\003%0106d' 0 0 > "$binlog" ;;
      esac
      When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
      The status should equal 1
      The path "$DATA_DIR/seeks" should not be exist
    End
  End

  Context "corrupt or unclean CRC32 close"
    Parameters
      "bad checksum"
      "wrong position"
      "bad CRC width"
      "later event"
      "in-use warning"
    End
    It "rejects $1 without a downgrade to NONE"
      case "$1" in
        "bad checksum") binlog_rc=1 ;;
        "wrong position") tail23="$header 127 CRC32 0xdeadbeef  Stop" ;;
        "bad CRC width") tail23="$header 128 CRC32 0x1234  Stop" ;;
        "later event") tail23="$crc_stop
$header 128 CRC32 0xdeadbeef  Rotate" ;;
        "in-use warning") warning="# Warning: this binlog is either in use or was not closed properly." ;;
      esac
      When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
      The status should equal 1
      The contents of file "$DATA_DIR/seeks" should equal "--start-position=105"
    End
  End

  It "rejects CRC32 output at the NONE position"
    tail23=""
    tail19="$crc_stop"
    When call verify_clean_binlog_close_for_xa_commit_o1 "$prefix"
    The status should equal 1
  End

  timeout() (
    echo "$MARIADB_AUTO_UPGRADE $*" >> "$DATA_DIR/calls"
    if [ -f "$DATA_DIR/runtime-overrides.d/log_error.cnf" ]; then
      case " $* " in
        *" --defaults-extra-file=$DATA_DIR/runtime-overrides.cnf"*" --skip-log-error "*) ;;
        *) exec 2>> "$DATA_DIR/user-error.log" ;;
      esac
    fi
    case "$*" in
      *--tc-heuristic-recover=COMMIT)
        [ -f "$attempted" ] || return 2
        if [ "${fence_at:-}" = recovery ]; then touch "$DATA_DIR/.prestop-fence-started"; fi
        echo "$recovery" >&2
        return "${recover_rc:-1}" ;;
      *)
        if [ "${fence_at:-}" = probe ]; then touch "$DATA_DIR/.prestop-fence-started"; fi
        echo "$probe" >&2
        return "${probe_rc:-1}" ;;
    esac
  )

  Context "preconditions"
    Parameters
      "clean exit"
      "preStop"
      "fresh datadir"
      "missing state"
      "already attempted"
      "unbounded probe"
      "unbounded recovery"
    End
    It "skips the offline probe for $1"
      rc=1
      case "$1" in
        "clean exit") rc=0 ;;
        "preStop") touch "$DATA_DIR/.prestop-fence-started" ;;
        "fresh datadir") rmdir "$DATA_DIR/mysql" ;;
        "missing state") rm "$prefix.state" ;;
        "already attempted") touch "$attempted" ;;
        "unbounded probe") XA_PROBE_TIMEOUT_SECONDS=0 ;;
        "unbounded recovery") XA_RECOVER_TIMEOUT_SECONDS=0 ;;
      esac
      When call recover_prepared_xa_on_startup_exit_once "$rc"
      The status should equal 1
      The path "$DATA_DIR/calls" should not be exist
    End
  End

  Context "probe"
    Parameters
      "zero prepared"
      "missing switch"
      "crash recovery failed"
      "TC error"
      "probe timeout"
      "probe killed"
      "preStop"
    End
    It "withholds COMMIT for $1"
      case "$1" in
        "zero prepared") probe="Found 0 prepared transactions! --tc-heuristic-recover" ;;
        "missing switch") probe="Found 1 prepared transactions!" ;;
        "crash recovery failed") probe="$probe Crash recovery failed" ;;
        "TC error") probe="$probe Can't init tc log" ;;
        "probe timeout") probe_rc=124 ;;
        "probe killed") probe_rc=137 ;;
        "preStop") fence_at=probe ;;
      esac
      When call recover_prepared_xa_on_startup_exit_once 1
      The status should equal 1
      The stderr should include "$probe"
      The path "$attempted" should not be exist
      The path "$XA_RECOVER_OUT_FILE" should not be exist
    End
  End

  run_stalled_probe() (
    unset -f timeout
    export DATA_DIR PATH="$DATA_DIR/bin:$PATH"
    mkdir -p "$DATA_DIR/bin"
    cat > "$DATA_DIR/bin/docker-entrypoint.sh" <<'SH'
#!/bin/sh
trap '' TERM
echo "probe started" >&2
sleep 30
touch "$DATA_DIR/survived"
SH
    chmod +x "$DATA_DIR/bin/docker-entrypoint.sh"
    XA_PROBE_TIMEOUT_SECONDS=1 recover_prepared_xa_on_startup_exit_once 1
  )

  It "kills a probe that ignores TERM before its sleep completes"
    When call run_stalled_probe
    The status should equal 1
    The stderr should include "probe started"
    The path "$DATA_DIR/survived" should not be exist
    The path "$attempted" should not be exist
    The path "$XA_RECOVER_OUT_FILE" should not be exist
  End

  Context "offline COMMIT"
    Parameters
      "missing mode"
      "missing restart"
      "failed"
      "recovery timeout"
      "recovery killed"
      "preStop"
    End
    It "blocks the retry for $1 and consumes the attempt"
      case "$1" in
        "missing mode") recovery="Please restart without --tc-heuristic-recover" ;;
        "missing restart") recovery="Heuristic crash recovery mode" ;;
        "failed") recovery="$recovery Heuristic crash recovery failed" ;;
        "recovery timeout") recover_rc=124 ;;
        "recovery killed") recover_rc=137 ;;
        "preStop") fence_at=recovery ;;
      esac
      When call recover_prepared_xa_on_startup_exit_once 1
      The status should equal 1
      The stderr should include "$recovery"
      The file "$attempted" should be exist
    End
  End

  attempt_twice() {
    recover_prepared_xa_on_startup_exit_once 1 || return 2
    recover_prepared_xa_on_startup_exit_once 1
  }
  It "keeps the binlog and GTID context offline, audits and commits at most once"
    args="docker-entrypoint.sh mariadbd --defaults-extra-file=$DATA_DIR/runtime-overrides.cnf --datadir=$DATA_DIR --tmpdir=$DATA_DIR/tmp --server-id=2 --gtid-domain-id=2 --log-bin=$prefix --skip-log-error --skip-networking --skip-slave-start=ON --read-only=ON --thread-cache-size=100 --rpl-semi-sync-master-wait-point=AFTER_SYNC"
    When call attempt_twice
    The status should equal 1
    The stderr should include "decision=xa-heuristic-commit-recovery"
    The stderr should include "Can't init tc log"
    The contents of file "$DATA_DIR/log/startup-fence.log" should include "decision=xa-heuristic-commit-recovery"
    The contents of file "$DATA_DIR/calls" should equal "0 --kill-after=5 30 $args
0 --kill-after=10 60 $args --tc-heuristic-recover=COMMIT"
  End

  configure_log_error() {
    mkdir -p "$DATA_DIR/runtime-overrides.d"
    printf '[mysqld]\nlog_error = %s/user-error.log\n' "$DATA_DIR" > "$DATA_DIR/runtime-overrides.d/log_error.cnf"
  }

  It "overrides log_error for the offline probe and recovery"
    configure_log_error
    When call recover_prepared_xa_on_startup_exit_once 1
    The status should be success
    The stderr should include "decision=xa-heuristic-commit-recovery"
    The path "$DATA_DIR/user-error.log" should not be exist
  End

  run_normal_start() (
    export DATA_DIR PATH="$DATA_DIR/bin:$PATH"
    mkdir -p "$DATA_DIR/bin"
    cat > "$DATA_DIR/bin/docker-entrypoint.sh" <<'SH'
#!/bin/sh
echo "$*"
[ "$2" = "--defaults-extra-file=$DATA_DIR/runtime-overrides.cnf" ] || exit 1
case " $* " in *" --skip-log-error "*) exit 1 ;; esac
log=$(awk '$1 == "log_error" {print $3}' "$DATA_DIR/runtime-overrides.d/log_error.cnf")
echo started >> "$log"
SH
    chmod +x "$DATA_DIR/bin/docker-entrypoint.sh"
    eval "$(sed -n '/^start_mariadbd_process() {$/,/^}$/p' "$entrypoint")"
    prestop_watchdog_log() { :; }
    prestop_fence_watchdog() { :; }
    start_mariadbd_process "127.0.0.1" "bootstrap-local-only"
    wait "$PRESTOP_WATCHDOG_PID"
    wait "$MARIADB_PID"
  )

  It "preserves the configured log_error during normal startup"
    configure_log_error
    When call run_normal_start
    The status should be success
    The output should include "mariadbd --defaults-extra-file=$DATA_DIR/runtime-overrides.cnf"
    The output should not include "--skip-log-error"
    The contents of file "$DATA_DIR/user-error.log" should equal "started"
  End

  bootstrap() (
    eval "$(sed -n '
      /^mark_replication_pending() {$/,/^}$/p
      /^stop_mariadbd_process() {$/,/^}$/p
    ' "$entrypoint")"
    prestop_watchdog_log() { :; }
    start_mariadbd_process() { echo "$*"; MARIADB_PID=$2; PRESTOP_WATCHDOG_PID=42; }
    wait_for_mariadb_local() {
      if [ "${fence_at:-}" = "$MARIADB_PID" ]; then
        touch "$DATA_DIR/.prestop-fence-started"
        return 1
      fi
      if [ "$MARIADB_PID" = bootstrap-local-only ]; then
        [ "${initial_ready:-}" = yes ]
      else
        [ "$retry_rc" = 0 ]
      fi
    }
    wait_for_internal_local_admin() { echo ready; }
    kill() { [ "$1" = -0 ] || echo "kill $*"; }
    wait() {
      echo "wait $*"
      case "$1" in
        bootstrap-local-only) return 17 ;;
        bootstrap-local-only-after-xa-recover) return "$retry_rc" ;;
      esac
    }
    eval "$(sed -n '/^start_mariadbd_process "127.0.0.1" "bootstrap-local-only"$/,/^wait_for_internal_local_admin /p' "$entrypoint")"
  )
  It "returns the original failure when the disk gate fails"
    rm "$prefix.state"
    When call bootstrap
    The status should equal 17
    The output should not include "after-xa-recover"
    The path "$DATA_DIR/calls" should not be exist
  End

  It "clears an old attempt after a successful initial bootstrap"
    touch "$attempted"
    initial_ready=yes
    When call bootstrap
    The status should be success
    The output should include "ready"
    The path "$attempted" should not be exist
    The path "$DATA_DIR/calls" should not be exist
  End

  Context "bootstrap retry"
    Parameters
      0
      18
    End
    It "reaps the watchdog before the only local retry and forwards status $1"
      retry_rc=$1
      When call bootstrap
      The status should equal "$1"
      The stderr should include "decision=xa-heuristic-commit-recovery"
      The output should include "wait bootstrap-local-only
kill 42
wait 42
127.0.0.1 bootstrap-local-only-after-xa-recover"
      if [ "$retry_rc" = 0 ]; then
        The path "$attempted" should not be exist
      else
        The file "$attempted" should be exist
      fi
    End
  End

  restart_after_failed_retry() {
    retry_rc=18
    rc=0
    bootstrap || rc=$?
    [ "$rc" = 18 ] || return 2
    rm -f "$XA_PROBE_OUT_FILE" "$XA_RECOVER_OUT_FILE" "$DATA_DIR/calls"
    bootstrap
  }

  It "blocks another recovery after a container restart on the same datadir"
    When call restart_after_failed_retry
    The status should equal 17
    The output should include "bootstrap-local-only-after-xa-recover"
    The stderr should include "decision=xa-heuristic-commit-recovery"
    The file "$attempted" should be exist
    The path "$DATA_DIR/calls" should not be exist
  End

  Parameters
    "bootstrap-local-only"
    "bootstrap-local-only-after-xa-recover"
  End
  It "stops $1 and reaps its watchdog if preStop interrupts local readiness"
    fence_at=$1
    retry_rc=18
    When call bootstrap
    The status should equal 1
    The output should include "kill -TERM $1
wait $1
kill 42
wait 42"
    The file "$DATA_DIR/.replication-pending" should be exist
    if [ "$1" = bootstrap-local-only ]; then
      The path "$DATA_DIR/calls" should not be exist
    else
      The stderr should include "decision=xa-heuristic-commit-recovery"
      The file "$attempted" should be exist
    fi
  End
End
