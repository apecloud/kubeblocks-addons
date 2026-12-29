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

  fenced_rejoin() {
    bash -s "$scripts/replication-entrypoint.sh" <<'BASH'
DATA_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DATA_DIR"' EXIT
LOG="$DATA_DIR/calls"
fence="$DATA_DIR/.prestop-fence-started"
SERVICE_ID=1 PRIMARY_HOST=primary-svc MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=pass
LOCAL=(fake_local)
eval "$(sed -n '
  /^keep_replica_pending_until_healthy() {$/,/^}$/p
  /^configure_replication_from_primary_service_once() {$/,/^}$/p
' "$1")"

record() { echo "$1" >> "$LOG"; }
mark_replication_pending() { record pending; }
set_replica_read_only() { record read_only; }
query_primary_service_server_id() { echo 2; }
local_has_user_tables() { return 1; }
mariadb() { record mariadb; }
prestop_watchdog_log() { :; }
query_slave_status_verbose() { :; }
replica_lock_abort_if_syncer_primary() { return 0; }
lock_remote_root_writes() { return 0; }
set_fail_closed_read_only() { touch "$fence"; }
lock_local_root_writes() { record lock_local_root_writes; }
wait_for_replication_healthy() { record wait_for_replication_healthy; }
fake_local() {
  record "$2"
  if [ "$2" = "SELECT @@global.gtid_slave_pos;" ]; then touch "$fence"; fi
}

touch "$fence"
configure_replication_from_primary_service_once test
[ "$?" -eq 1 ] && [ ! -s "$LOG" ] || exit 11

rm "$fence"
: > "$LOG"
configure_replication_from_primary_service_once test
[ "$?" -eq 1 ] && [ -f "$fence" ] || exit 12
grep -Eq 'CHANGE MASTER|START SLAVE' "$LOG" && exit 12

rm "$fence"
: > "$LOG"
keep_replica_pending_until_healthy test
[ "$?" -eq 1 ] && [ -f "$fence" ] || exit 13
! grep -Eq 'START SLAVE|lock_local_root_writes|wait_for_replication_healthy' "$LOG"
BASH
  }

  It "stops replica rejoin when preStop starts before or during reconciliation"
    When call fenced_rejoin
    The status should be success
  End

  fenced_startup() {
    bash -s "$scripts/replication-entrypoint.sh" <<'BASH'
loop_code=$(awk '
  index($0, "elif [ -n \"${PRIMARY_SID}\" ] || [ \"${POD_INDEX}\" -gt 0 ]; then") == 1 { replica = 1 }
  replica && /^else$/ { exit }
  replica && /^  while true; do$/ { loop = 1 }
  loop { print }
  loop && /^  done$/ { exit }
' "$1")
[ -n "$loop_code" ] || exit 1
DATA_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DATA_DIR"' EXIT
fence="$DATA_DIR/.prestop-fence-started"
LOG="$DATA_DIR/calls"
SERVICE_ID=1 PRIMARY_HOST=primary-svc MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=pass
LOCAL=(fake_local)
sleep() { sleeps=$((sleeps + 1)); if [ "$sleeps" -gt 2 ]; then exit 99; fi; }
timeout() {
  echo primary-query >> "$LOG"
  if [ "$scenario" != entry ]; then echo 2; fi
}
reconcile_sql_listener_for_syncer_primary_once() { return 0; }
local_primary_role_published() { return 1; }
fail_closed_for_gtid_divergence() { return 1; }
mariadb() { echo 0-2-1; }
fake_local() {
  echo "$2" >> "$LOG"
  case "$2" in
    "SELECT @@global.gtid_slave_pos;") if [ "$scenario" = query ]; then touch "$fence"; fi ;;
    "SHOW SLAVE STATUS;") echo configured ;;
  esac
}
publish_replica_after_rejoin_ready() {
  echo publish >> "$LOG"
  [ "$scenario" = publish ] || return 0
  touch "$fence"
  return 1
}

failed=0
for scenario in entry query publish; do
  rm -f "$fence"
  : > "$LOG"
  rc=0
  (
    (exit 42) & MARIADB_PID=$!
    sleeps=0 _no_primary_iters=0
    if [ "$scenario" = entry ]; then touch "$fence"; fi
    eval "$loop_code" >/dev/null
  ) || rc=$?
  if [ "$rc" -eq 42 ] && [ -f "$fence" ]; then
    case "$scenario" in
      entry) [ ! -s "$LOG" ] && continue ;;
      query) ! grep -Eq 'CHANGE MASTER|START SLAVE' "$LOG" && continue ;;
      publish) grep -q '^publish$' "$LOG" && [ "$(grep -c 'CHANGE MASTER' "$LOG")" -eq 1 ] &&
        [ "$(grep -c primary-query "$LOG")" -eq 1 ] && continue ;;
    esac
  fi
  echo "$scenario rc=$rc queries=$(grep -c primary-query "$LOG") changes=$(grep -c 'CHANGE MASTER' "$LOG")" >&2
  failed=1
done
exit "$failed"
BASH
  }

  It "waits for mariadbd when preStop fences initial replica setup or its retry"
    When call fenced_startup
    The status should be success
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
