# shellcheck shell=sh

Describe "MariaDB replication shutdown"
  scripts="${SHELLSPEC_CWD:?}/addons/mariadb/scripts"

  watchdog() {
    sed -n '/^prestop_fence_watchdog() {$/,/^}$/p' "$scripts/replication-entrypoint.sh"
    ! grep -q 'stop_mariadbd_for_prestop' "$scripts/replication-entrypoint.sh"
  }

  It "keeps the watchdog fencing without stopping mariadbd"
    When call watchdog
    The status should be success
    The output should include "mark_replication_pending"
    The output should include "pause_syncer_for_prestop"
    The output should include "fence_read_only_for_prestop"
    The output should not include "kill -TERM"
    The output should not include "kill -KILL"
  End

  Context "preStop"
    setup() {
      TEST_DIR=$(mktemp -d)
      export PID_FILE="$TEST_DIR/pid" EVENT_LOG="$TEST_DIR/events"
      mkdir "$TEST_DIR/bin"
      cat > "$TEST_DIR/bin/timeout" <<'SH'
#!/bin/sh
shift
exec "$@"
SH
      cat > "$TEST_DIR/bin/pidof" <<'SH'
#!/bin/sh
[ -f "$PID_FILE" ] && cat "$PID_FILE"
SH
      cat > "$TEST_DIR/bin/sleep" <<'SH'
#!/bin/sh
exec /bin/sleep 0.05
SH
      cat > "$TEST_DIR/bin/mariadb" <<'SH'
#!/bin/sh
case "$3" in
  -S) mode=socket ;;
  -h127.0.0.1) mode=tcp ;;
  *) exit 1 ;;
esac
case "$6" in
  "SET GLOBAL read_only = "*|"STOP SLAVE"*|"FLUSH LOCAL ENGINE LOGS;")
    echo "$mode|$6" >> "$EVENT_LOG" ;;
esac
case "$FAIL_SQL:$6" in
  "sql_thread:STOP SLAVE SQL_THREAD;"|"all:STOP SLAVE SQL_THREAD;") exit 124 ;;
  "all:STOP SLAVE IO_THREAD;"|"all:FLUSH LOCAL ENGINE LOGS;") exit 124 ;;
esac
SH
      chmod +x "$TEST_DIR/bin/"*

      /bin/sh -s <<'SH' &
trap 'echo TERM >> "$EVENT_LOG"; rm -f "$PID_FILE"; kill "$timer"; wait "$timer" 2>/dev/null; exit 0' TERM
/bin/sleep 30 &
timer=$!
echo $$ > "$PID_FILE"
wait "$timer"
SH
      server=$!
      attempts=100
      until [ -s "$PID_FILE" ]; do
        [ "$attempts" -gt 0 ] || return 1
        attempts=$((attempts - 1))
        /bin/sleep 0.02
      done
    }

    cleanup() {
      if [ -f "$PID_FILE" ]; then kill "$server" 2>/dev/null || :; fi
      wait "$server" 2>/dev/null || :
      rm -rf "${TEST_DIR:?}"
    }
    BeforeEach setup
    AfterEach cleanup

    prestop() {
      PATH="$TEST_DIR/bin:$PATH" MARIADB_DATADIR="$TEST_DIR" FAIL_SQL="$1" \
        /bin/sh "$scripts/replication-prestop.sh"
    }

    It "fences, stops IO before SQL and flushes locally before TERM"
      When call prestop none
      The status should be success
      The output should include "end status=complete"
      The contents of file "$EVENT_LOG" should equal "socket|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
tcp|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
socket|STOP SLAVE IO_THREAD;
socket|STOP SLAVE SQL_THREAD;
socket|FLUSH LOCAL ENGINE LOGS;
TERM"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End

    It "stops IO first and still flushes before TERM when SQL times out"
      When call prestop sql_thread
      The status should be success
      The output should include "socket-stop-slave-sql rc=124"
      The output should include "end status=complete"
      The contents of file "$EVENT_LOG" should equal "socket|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
tcp|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
socket|STOP SLAVE IO_THREAD;
socket|STOP SLAVE SQL_THREAD;
socket|FLUSH LOCAL ENGINE LOGS;
TERM"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End

    It "retries only failed IO and flush operations over TCP and still sends TERM"
      When call prestop all
      The status should be success
      The output should include "socket-stop-slave-sql rc=124"
      The output should include "end status=complete"
      The contents of file "$EVENT_LOG" should equal "socket|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
tcp|SET GLOBAL read_only = NO_LOCK_NO_ADMIN;
socket|STOP SLAVE IO_THREAD;
tcp|STOP SLAVE IO_THREAD;
socket|STOP SLAVE SQL_THREAD;
socket|FLUSH LOCAL ENGINE LOGS;
tcp|FLUSH LOCAL ENGINE LOGS;
TERM"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End
  End
End
