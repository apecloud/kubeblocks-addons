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

  managed_stop() {
    sed -n '/^stop_mariadbd_process() {$/,/^}$/p' "$scripts/replication-entrypoint.sh"
  }

  It "signals and waits for the managed child without name lookup or forced kill"
    When call managed_stop
    The output should include "local mariadbd_pid=\"\${MARIADB_PID:-}\""
    The output should include "kill -0 \"\${mariadbd_pid}\""
    The output should include "kill -TERM \"\${mariadbd_pid}\""
    The output should include "wait \"\${mariadbd_pid}\""
    The output should not include "mariadbd_pids"
    The output should not include "kill -KILL"
  End

  fence_during_listener_stop() {
    bash -s "$scripts/replication-entrypoint.sh" "$1" <<'BASH'
DATA_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DATA_DIR"' EXIT
LOCAL=(true)
eval "$(sed -n '/^expose_sql_listener_for_.*_role() {$/,/^}$/p' "$1")"

prestop_watchdog_log() { echo "$*"; }
mark_replication_pending() { echo pending; }
open_ha_startup_gate() { :; }
stop_mariadbd_process() {
  echo stop
  # Simulate the old child exiting after preStop has raised the fence.
  touch "$DATA_DIR/.prestop-fence-started" &
  wait "$!"
}
start_mariadbd_process() { echo start; }
wait_for_mariadb_local() { :; }
set_fail_closed_read_only() { :; }
lock_local_root_writes() { :; }
reset_semisync_master_ack_receiver_if_enabled() { :; }
ensure_semisync_primary_role() { :; }
set_primary_read_write() { :; }

"expose_sql_listener_for_${2}_role" test
rc=$?
if [ -f "$DATA_DIR/.sql-listener-ready" ]; then echo ready; fi
exit "$rc"
BASH
  }

  It "does not restart the replica when preStop begins during listener stop"
    When call fence_during_listener_stop safe
    The status should equal 1
    The output should equal "pending
sql-listener-expose-begin label=test
stop
skip-sql-listener-expose label=test reason=prestop-fence-started
pending"
  End

  It "does not restart the primary when preStop begins during listener stop"
    When call fence_during_listener_stop primary
    The status should equal 1
    The output should equal "pending
sql-listener-primary-expose-begin label=test
stop
skip-sql-listener-primary-expose label=test reason=prestop-fence-started
pending"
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
  case "$scenario:$2" in
    "query:SELECT @@global.gtid_slave_pos;"|io_sql:*"START SLAVE IO_THREAD;"*) touch "$fence" ;;
  esac
}

touch "$fence"
configure_replication_from_primary_service_once test
[ "$?" -eq 1 ] && [ ! -s "$LOG" ] || exit 11

rm "$fence"
: > "$LOG"
scenario=query
configure_replication_from_primary_service_once test
[ "$?" -eq 1 ] && [ -f "$fence" ] || exit 12
grep -Eq 'CHANGE MASTER|START SLAVE' "$LOG" && exit 12

rm "$fence"
: > "$LOG"
scenario=io_sql
configure_replication_from_primary_service_once test
[ "$?" -eq 1 ] && [ -f "$fence" ] || exit 14
grep -q 'START SLAVE IO_THREAD;' "$LOG" || exit 14
grep -q 'START SLAVE SQL_THREAD;' "$LOG" && exit 14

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
    *"START SLAVE IO_THREAD;"*) if [ "$scenario" = io_sql ]; then touch "$fence"; fi ;;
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
for scenario in entry query io_sql publish; do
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
      io_sql) grep -q 'START SLAVE IO_THREAD;' "$LOG" &&
        ! grep -Eq 'START SLAVE SQL_THREAD;|^publish$' "$LOG" && continue ;;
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

    wait_with_pidof_gap() {
      /bin/sh -s -- "$scripts/replication-prestop.sh" "$server" "$1" <<'SH'
eval "$(sed -n '/^mariadbd_pids() {$/,/^$/p' "$1")"
prestop_log() { echo "$*"; }
sleep() { :; }
if [ "$3" = missed ]; then
  pidof() { return 1; }
  wait_mariadbd_exit 1 1 1 "$2"
else
  (exit 0) & old=$!
  wait "$old"
  replacement="$2"
  if [ "$3" = after_kill ]; then
    pidof() { echo "$replacement"; }
    wait_mariadbd_exit 5 5 0 "$old"
    exit $?
  fi
  # The sampled PID exited before the liveness check. Its replacement
  # only becomes visible in the next poll.
  pidof() { if [ "$i" = 0 ]; then echo "$old"; else echo "$replacement"; fi; }
  wait_mariadbd_exit 2 2 1 "$old"
fi
SH
    }

    It "keeps waiting when pidof misses a live PID already sent TERM"
      When call wait_with_pidof_gap missed
      The status should be failure
      The output should include "mariadbd still running after 1s pids=$server"
    End

    It "checks for a replacement after the sampled PID exits"
      When call wait_with_pidof_gap replaced
      The status should be failure
      The output should include "term mariadbd pids=$server"
    End

    It "reports an untracked mariadbd after KILL without sending it TERM"
      When call wait_with_pidof_gap after_kill
      The status should equal 1
      The output should include "mariadbd still running after 5s pids=$server"
      The output should not include "mariadbd exited"
      The output should not include "term mariadbd"
    End

    # Reap each child immediately so pidof never reports a zombie after KILL.
    mock_mariadbd() {
      if [ "$2" = ignore ]; then
        /bin/sh -c 'trap "" TERM; echo $$ > "$1"; exec /bin/sleep 30' sh "$1" &
      else
        /bin/sh -s -- "$1" "$2" "$3" <<'SH' &
termed=0
trap 'echo "TERM$3" >> "$EVENT_LOG"; termed=1' TERM
echo $$ > "$1"
# Bound the wait even if a regression skips both TERM and KILL.
attempts=1500
while [ "$attempts" -gt 0 ]; do
  read -r tick < "$TICKS"
  if [ "$termed" = 1 ] && [ "$tick" -ge "$2" ]; then exit 0; fi
  attempts=$((attempts - 1))
  /bin/sleep 0.02
done
exit 1
SH
      fi
      status=0
      wait "$!" 2>/dev/null || status=$?
      rm "$1"
      return "$status"
    }

    # Each argument after the initial tick and delay is an exit tick or "ignore".
    prestop_with_pids() {
      export TICKS="$TEST_DIR/ticks" TICK_DELAY="$2"
      echo "$1" > "$TICKS"
      shift 2
      cat > "$TEST_DIR/bin/sleep" <<'SH'
#!/bin/sh
read -r n < "$TICKS"
echo "$((n + 1))" > "$TICKS.tmp" && mv "$TICKS.tmp" "$TICKS"
exec /bin/sleep "$TICK_DELAY"
SH
      cat > "$TEST_DIR/bin/pidof" <<'SH'
#!/bin/sh
read -r n < "$TICKS"
if [ "$n" -lt 0 ]; then echo 0 > "$TICKS"; exit 1; fi
for i in 1 2 3; do
  file="$MARIADB_DATADIR/$i.pid"
  if [ "$n" -ge "$(((i - 1) * 10))" ] && [ -s "$file" ]; then cat "$file"; fi
done
SH
      expected=0 failures=0
      if [ "$1" = ignore ]; then expected=137; fi
      wrappers="" targets="" index=0
      for finish in "$@"; do
        index=$((index + 1))
        file="$TEST_DIR/$index.pid"
        mock_mariadbd "$file" "$finish" "$index" &
        wrappers="$wrappers $!"
        attempts=100
        until [ -s "$file" ]; do
          [ "$attempts" -gt 0 ] || return 1
          attempts=$((attempts - 1))
          /bin/sleep 0.01
        done
        targets="$targets $(cat "$file")"
      done
      prestop none || failures=1
      for wrapper in $wrappers; do
        status=0
        wait "$wrapper" || status=$?
        echo "child exit=$status"
        [ "$status" -eq "$expected" ] || failures=1
      done
      log="$TEST_DIR/log/prestop-fence.log"
      [ "$(grep -c 'term mariadbd pids=' "$log")" -eq "$#" ] || return 1
      for target in $targets; do
        grep -Eq "term mariadbd pids=$target( |$)" "$log" || return 1
      done
      [ "$failures" -eq 0 ]
    }

    It "sends TERM to mariadbd first seen in the wait loop"
      When call prestop_with_pids -1 0.05 0
      The status should be success
      The output should include "mariadbd pid not found before term"
      The output should include "term mariadbd pids="
      The output should not include "kill mariadbd"
      The output should include "end status=complete"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End

    It "extends the grace period for a replacement mariadbd"
      When call prestop_with_pids 0 0.05 10 18
      The status should be success
      The contents of file "$EVENT_LOG" should include "TERM2"
      The output should not include "kill mariadbd"
      The output should include "end status=complete"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End

    It "caps the TERM wait at 30 seconds even as new processes appear"
      When call prestop_with_pids 0 0.02 ignore ignore ignore
      The status should be success
      The output should include "mariadbd still running after 30s"
      The output should include "kill mariadbd pids="
      The output should include "end status=complete"
      The file "$TEST_DIR/.prestop-fence-complete" should be exist
    End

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

  fenced_publish_after_expose() {
    bash -s "$scripts/replication-entrypoint.sh" <<'BASH'
DATA_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DATA_DIR"' EXIT
LOG="$DATA_DIR/calls"
fence="$DATA_DIR/.prestop-fence-started"
LOCAL=(fake_local)
eval "$(sed -n '/^publish_replica_after_rejoin_ready() {$/,/^}$/p' "$1")"

keep_replica_pending_until_healthy() { :; }
set_replica_read_only() { echo "$1" >> "$LOG"; }
expose_sql_listener_for_safe_role() { echo expose >> "$LOG"; touch "$fence"; }
fake_local() { echo "${!#}" >> "$LOG"; }
wait_for_replication_healthy() { echo wait_healthy >> "$LOG"; }
recover_semisync_slave_health_after_rejoin() { echo recover_semisync >> "$LOG"; }
mark_replication_ready() { echo ready >> "$LOG"; }

publish_replica_after_rejoin_ready test >/dev/null
[ "$?" -eq 1 ] && [ -f "$fence" ] || exit 1
grep -q '^expose$' "$LOG" &&
  ! grep -Eq 'START SLAVE|after-expose|wait_healthy|recover_semisync|^ready$' "$LOG"
BASH
  }

  It "skips replication startup when preStop begins during listener exposure"
    When call fenced_publish_after_expose
    The status should be success
  End

  fenced_semisync_recovery() {
    bash -s "$scripts/replication-entrypoint.sh" <<'BASH'
DATA_DIR=$(mktemp -d) || exit 1
trap 'rm -rf "$DATA_DIR"' EXIT
LOG="$DATA_DIR/calls"
fence="$DATA_DIR/.prestop-fence-started"
LOCAL=(fake_local)
eval "$(sed -n '
  /^recover_semisync_slave_health_after_rejoin() {$/,/^}$/p
  /^publish_replica_after_rejoin_ready() {$/,/^}$/p
' "$1")"

keep_replica_pending_until_healthy() { :; }
set_replica_read_only() { :; }
expose_sql_listener_for_safe_role() { :; }
wait_for_replication_healthy() { :; }
mark_replication_ready() { echo ready >> "$LOG"; }
fake_local() {
  case "${!#}" in
    *rpl_semi_sync_slave_enabled*) echo 1 ;;
    *Rpl_semi_sync_slave_status*)
      echo show_status >> "$LOG"
      if [ "$scenario" = poll_loop ]; then touch "$fence"; fi
      printf 'Rpl_semi_sync_slave_status\tOFF\n' ;;
    *"START SLAVE IO_THREAD;"*) echo restart_io >> "$LOG" ;;
  esac
}
sleep() {
  case "$scenario" in
    poll_loop) SECONDS=$((SECONDS + 2)) ;;
    before_io_restart) SECONDS=$((SECONDS + 10)); touch "$fence" ;;
    unfenced_off_still_ready) SECONDS=$((SECONDS + 15)) ;;
  esac
}

for scenario in poll_loop before_io_restart unfenced_off_still_ready; do
  rm -f "$fence"
  : > "$LOG"
  publish_replica_after_rejoin_ready test >/dev/null
  rc=$?
  if [ "$scenario" = unfenced_off_still_ready ]; then
    [ "$rc" -eq 0 ] && grep -q '^restart_io$' "$LOG" && grep -q '^ready$' "$LOG" || exit 1
  else
    [ "$rc" -eq 1 ] && [ -f "$fence" ] && ! grep -Eq 'restart_io|^ready$' "$LOG" || exit 1
    if [ "$scenario" = poll_loop ]; then
      [ "$(grep -c '^show_status$' "$LOG")" -eq 1 ] || exit 1
    fi
  fi
done
BASH
  }

  It "aborts semisync recovery on preStop but still publishes an unfenced OFF replica"
    When call fenced_semisync_recovery
    The status should be success
  End
End
