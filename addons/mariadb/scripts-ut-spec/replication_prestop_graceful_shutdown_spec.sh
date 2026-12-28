# shellcheck shell=bash

Describe "MariaDB replication shutdown"
  setup() {
    dir=$(mktemp -d)
    TEST_ORIG_PATH="$PATH"
    if ! command -v flock >/dev/null 2>&1; then
      cat > "$dir/flock" <<'SH'
#!/bin/sh
[ "$1" = -n ] || exit 1
exec python3 -c '
import errno, fcntl, os, sys
fd = int(sys.argv[1])
if (fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE) == os.O_RDONLY:
    raise OSError(errno.EBADF, "read-only lock fd")
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
' "$2" 2>/dev/null
SH
      chmod +x "$dir/flock"
      ln -s "$(command -v dash || printf '%s' "$BASH")" "$dir/sh"
      export PATH="$dir:$PATH"
    fi
    touch "$dir/.replication-ready"
  }
  cleanup() {
    export PATH="$TEST_ORIG_PATH"
    rm -rf "${dir:?}"
  }
  BeforeEach setup
  AfterEach cleanup

  # Run the entire hook under sh. Intercept signals, SQL and the clock.
  prestop() {
    MARIADB_DATADIR="$dir" MARIADB_PRESTOP_TERM_WAIT_SECONDS="$2" \
      sh -s -- "$1" "${3:-0}" <<'SH'
scenario=$1
sql_delay=$2
elapsed=0
exec 3>>"$MARIADB_DATADIR/actions"
if [ "$scenario" = lock-timeout ]; then
  MARIADB_REPL_OP_LOCK_POLL_SECONDS=1
fi
date() {
  if [ "$1" = +%s ]; then
    echo $((1700000000 + elapsed))
  else
    command date "$@"
  fi
}
timeout() {
  [ "$2" = mariadb ] || return 0
  case "$5" in -S) transport=socket ;; *) transport=tcp ;; esac
  case "$8" in
    *"REVOKE ALL"*) [ "$scenario" != lock-failure ]; return ;;
    "SET GLOBAL read_only = "*)
      echo "fence $transport" >&3
      if [ "$scenario" = lock-timeout ]; then elapsed=88; fi
      [ "$scenario" != fallback ] || [ "$transport" = tcp ]
      return ;;
    "STOP SLAVE;") action=stop ;;
    "SET SESSION sql_log_bin=0; FLUSH ENGINE LOGS; SET SESSION sql_log_bin=1;")
      elapsed=$((elapsed + sql_delay))
      if [ "$scenario" = release ]; then rm -f "$MARIADB_DATADIR/.prestop-fence-started"; fi
      action=flush ;;
    *) return 0 ;;
  esac
  echo "$action $transport $1" >&3
  [ "$scenario" != fallback ] || [ "$transport" = tcp ]
}
pidof() {
  if [ "$scenario" = release ]; then
    (exec 6<&-; exec 6<>"$MARIADB_DATADIR/.replication-op.lock"; flock -n 6) && echo unlocked >&3
  fi
  if [ "$scenario" = late ]; then
    touch "$MARIADB_DATADIR/flushed"
    i=0
    until [ -f "$MARIADB_DATADIR/reconciled" ]; do
      i=$((i + 1))
      [ "$i" -le 250 ] || { echo "barrier timeout" >&3; break; }
      command sleep 0.02
    done
  fi
  echo lookup >&3
  [ "$scenario" = absent ] || echo "41 42"
}
sleep() {
  if [ "$scenario" = in-flight ] || [ "$scenario" = late ]; then
    # Signal contention and use real polling while the other process holds the lock.
    touch "$MARIADB_DATADIR/lock-busy"
    command sleep "$1"
  else
    elapsed=$((elapsed + $1))
  fi
}
kill() {
  case "$1" in
    -0)
      [ "$2" = 42 ] || return 1
      [ "$scenario" = stuck ] || { [ "$scenario" = slow ] && [ -z "$killed" ]; }
      ;;
    *) echo "$elapsed $*" >&3
       if [ "$1" = -KILL ]; then killed=yes; fi ;;
  esac
}
. ../scripts/replication-prestop.sh
SH
  }

  It "drains both threads, flushes redo and then signals the original PIDs"
    When call prestop normal ""
    The status should be success
    The output should include "end status=complete"
    The contents of file "$dir/actions" should equal "fence socket
stop socket 10
flush socket 5
lookup
0 -TERM 41 42"
    The file "$dir/.prestop-fence-complete" should be exist
  End

  It "releases the lock after FLUSH before PID lookup even if the fence disappeared"
    When call prestop release ""
    The status should be success
    The output should include "replication-op-lock acquired"
    The contents of file "$dir/actions" should include "flush socket 5
unlocked
lookup"
  End

  It "uses TCP only if the socket operation failed"
    When call prestop fallback ""
    The status should be success
    The output should include "end status=complete"
    The contents of file "$dir/actions" should include "fence socket
fence socket
fence socket
fence tcp
stop socket 10
stop tcp 10
flush socket 5
flush tcp 5"
  End

  It "keeps the pod fenced and reports failure of both required root locks"
    When call prestop lock-failure ""
    The status should be success
    The output should include "prestop_lock_failed_both fail_closed=true tier=required"
    The contents of file "$dir/actions" should include "-TERM 41 42"
    The file "$dir/.prestop-fence-started" should be exist
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
  End

  Context "TERM timeout"
    Parameters
      75 ""
      75 "invalid"
      75 "-1"
      75 "0"
      2 "2"
    End
    It "waits $1 seconds with override '$2' and kills only survivors"
      When call prestop slow "$2"
      The status should be success
      The output should include "end status=complete"
      The contents of file "$dir/actions" should include "lookup
0 -TERM 41 42
$1 -KILL 42"
    End
  End

  Context "remaining TERM budget"
    Parameters
      69 "" 105
      105 "" 106
      110 "" 111
      69 "2" 71
    End
    It "limits the TERM wait after $1 seconds of SQL work with override '$2'"
      When call prestop slow "$2" "$1"
      The status should be success
      The output should include "end status=complete"
      The contents of file "$dir/actions" should include "$1 -TERM 41 42
$3 -KILL 42"
    End
  End

  It "marks failure after the additional five seconds"
    When call prestop stuck 1
    The status should be success
    The output should include "still running after 5s"
    The file "$dir/.prestop-fence-failed" should be exist
    The path "$dir/.prestop-fence-complete" should not be exist
  End

  It "skips signals and waiting when no PID was captured"
    When call prestop absent ""
    The status should be success
    The output should include "pid not found"
    The output should not include "exited after"
    The contents of file "$dir/actions" should not include "-TERM"
    The contents of file "$dir/actions" should not include "-KILL"
  End

  Describe "shared PVC lock"
    lock_info() {
      stat -c 'mode=%a inode=%i' "$dir/.replication-op.lock" 2>/dev/null ||
        stat -f 'mode=%Lp inode=%i' "$dir/.replication-op.lock"
    }

    upgrade_old_lock() {
      DATA_DIR=$dir
      eval "$(sed -n '/^chmod 0660 .*runtime-overrides\.cnf/ { n; p; }' ../scripts/replication-entrypoint.sh)"
      lock_info
    }

    It "upgrades the old 0644 lock in place at entrypoint startup"
      touch "$dir/.replication-op.lock"
      chmod 0644 "$dir/.replication-op.lock"
      before=$(lock_info)
      When call upgrade_old_lock
      The status should be success
      The output should equal "mode=666 ${before#* }"
    End

    It "leaves a symlink target's permissions unchanged"
      touch "$dir/target"
      chmod 0600 "$dir/target"
      ln -s target "$dir/.replication-op.lock"
      When call upgrade_old_lock
      The status should be success
      The output should include "mode="
      Assert test "$(stat -c %a "$dir/target" 2>/dev/null || stat -f %Lp "$dir/target")" = 600
    End

    lock_in_shell() {
      local rc=0
      MARIADB_DATADIR="$dir" "$1" -es -- "$2" <<'SH' || rc=$?
DATA_DIR=$MARIADB_DATADIR
eval "$(sed -n '
  /^data_dir() {$/,/^}$/p
  /^replication_op_lock_file() {$/,/^}$/p
  /^try_flock_replication_op_fd() {$/,/^}$/p
  /^acquire_replication_op_lock() {$/,/^}$/p
  /^release_replication_op_lock() {$/,/^}$/p
' "../scripts/replication-$1.sh")"
if flock --help 2>&1 | grep -q -- --fcntl; then
  try_flock_replication_op_fd() { flock --fcntl -n 6; }
fi
umask 077
acquire_replication_op_lock 1 || { echo "acquire=$?"; exit 1; }
python3 -c 'import fcntl, os; print("O_RDWR" if fcntl.fcntl(6, fcntl.F_GETFL) & os.O_ACCMODE == os.O_RDWR else "not O_RDWR")'
release_replication_op_lock
SH
      if [ -f "$dir/.replication-op.lock" ]; then lock_info; fi
      return "$rc"
    }

    Context "acquire_replication_op_lock"
      Parameters
        dash entrypoint
        dash member-join
        dash prestop
        dash roleprobe
        "$BASH" entrypoint
        "$BASH" member-join
        "$BASH" prestop
        "$BASH" roleprobe
      End

      It "takes a writable lock under umask 077 in $1 ($2)"
        When call lock_in_shell "$1" "$2"
        The status should be success
        The line 1 of output should equal "O_RDWR"
        The line 2 of output should include "mode=666 "
      End

      It "returns 1 without replacing a read-only lock in $1 ($2)"
        touch "$dir/.replication-op.lock"
        chmod 0444 "$dir/.replication-op.lock"
        before=$(lock_info)
        When call lock_in_shell "$1" "$2"
        The status should equal 1
        The output should equal "acquire=1
$before"
      End

      It "returns 1 when the lock directory is not writable in $1 ($2)"
        chmod 0555 "$dir"
        When call lock_in_shell "$1" "$2"
        The status should equal 1
        The output should equal "acquire=1"
        The path "$dir/.replication-op.lock" should not be exist
        chmod 0755 "$dir"
      End
    End
  End

  load_replication_ops() {
    DATA_DIR=$dir
    eval "$(sed -n '
      /^try_flock_replication_op_fd() {$/,/^}$/p
      /^acquire_replication_op_lock() {$/,/^}$/p
      /^release_replication_op_lock() {$/,/^}$/p
      /^check_replication_fence() {$/,/^}$/p
      /^run_locked_replication_start_sql() {$/,/^}$/p
      /^query_slave_status_verbose() {$/,/^}$/p
      /^slave_status_is_healthy() {$/,/^}$/p
      /^recover_semisync_slave_health_after_rejoin() {$/,/^}$/p
      /^mark_replication_pending() {$/,/^}$/p
      /^mark_replication_ready() {$/,/^}$/p
      /^publish_default_pod0_primary() {$/,/^}$/p
      /^configure_replication_from_primary_service_once() {$/,/^}$/p
      /^keep_replica_pending_until_healthy() {$/,/^}$/p
      /^publish_replica_after_rejoin_ready() {$/,/^}$/p
      /^reconcile_sql_listener_for_syncer_secondary_once() {$/,/^}$/p
    ' ../scripts/replication-entrypoint.sh)"
  }

  Context "entrypoint ready publication"
    publish_with_fault() (
      load_replication_ops
      local failed_marker=$1
      command touch "$dir/.replication-pending" "$dir/.primary-read-write-ready"
      echo prior > "$dir/.replication-divergence-pending"
      expose_sql_listener_for_primary_role() { return 0; }
      touch() {
        if [ "$failed_marker" = fence ] && [ "$1" = "$dir/.sql-listener-ready" ]; then
          command touch "$dir/.prestop-fence-started"
        fi
        [ "$1" != "$dir/$failed_marker" ] || return 1
        command touch "$@"
      }
      rm() {
        [ "$failed_marker" = .replication-ready ] || [ "$2" != "$dir/$failed_marker" ] || return 1
        command rm "$@"
      }
      publish_default_pod0_primary
    )
    Parameters
      .replication-ready
      .sql-listener-ready
      .replication-pending
      .replication-divergence-pending
      fence
    End
    It "returns to pending when publication fails on $1"
      When call publish_with_fault "$1"
      The status should equal 1
      The output should include "Default pod-0 primary publish failed; entering runtime role reconcile loop"
      The path "$dir/.replication-ready" should not be exist
      The path "$dir/.primary-read-write-ready" should not be exist
      The contents of file "$dir/.replication-divergence-pending" should equal prior
      The file "$dir/.replication-pending" should be exist
    End
  End

  timed_start() (
    load_replication_ops
    LOCAL=("$dir/mariadb")
    printf '%s\n' '#!/bin/sh' 'exec sleep 3' > "${LOCAL[0]}"
    chmod +x "${LOCAL[0]}"
    MARIADB_REPL_START_SQL_TIMEOUT=1
    rc=0
    run_locked_replication_start_sql -e "START SLAVE;" || rc=$?
    (acquire_replication_op_lock 1) || exit 98
    exit "$rc"
  )

  It "times out the entrypoint external SQL client and releases the lock"
    When call timed_start
    The status should equal 124
  End

  check_entrypoint_timeout_args() (
    load_replication_ops
    unset MYSQL_PWD
    export PATH="$dir:$PATH" DATA_DIR
    cat > "$dir/timeout" <<'SH'
#!/bin/sh
printf 'argv:[%s]\n' "$@" >> "$DATA_DIR/argv"
shift
exec "$@"
SH
    cat > "$dir/mariadb" <<'SH'
#!/bin/sh
echo "$#:${MYSQL_PWD+yes}:${MYSQL_PWD:-}" >> "$DATA_DIR/client"
SH
    chmod +x "$dir/timeout" "$dir/mariadb"
    for MARIADB_ROOT_PASSWORD in test-only-ep-marker ""; do
      LOCAL=(mariadb -uroot "-p${MARIADB_ROOT_PASSWORD}" -S "$dir/mysql.sock" -N -s)
      run_locked_replication_start_sql -e "START SLAVE;" || exit 1
      [ -z "${MYSQL_PWD+x}" ] || exit 1
    done
  )

  It "keeps the entrypoint client password out of timeout argv"
    When call check_entrypoint_timeout_args
    The status should be success
    The contents of file "$dir/argv" should include "argv:[START SLAVE;]"
    The contents of file "$dir/argv" should not include "test-only-ep-marker"
    The contents of file "$dir/argv" should not include "argv:[-p"
    The contents of file "$dir/argv" should not include "argv:[]"
    The contents of file "$dir/client" should equal "7:yes:test-only-ep-marker
7::"
  End

  Context "entrypoint SQL timeout"
    Parameters
      0
      01
      invalid
    End
    It "defaults invalid entrypoint SQL timeout $1 to ten seconds"
      load_replication_ops
      LOCAL=(/bin/echo)
      MARIADB_REPL_START_SQL_TIMEOUT=$1
      timeout() { echo "$1"; }
      When call run_locked_replication_start_sql -e "START SLAVE;"
      The status should be success
      The output should equal 10
    End
  End

  await_file() {
    local attempts=250
    until [ -f "$dir/$1" ]; do
      [ "$attempts" -gt 0 ] || exit 99
      attempts=$((attempts - 1))
      command sleep 0.02
    done
  }

  reconcile_during_shutdown() (
    load_replication_ops
    scenario=$1
    LOCAL=(local_sql)
    query_local_syncer_role() { echo secondary; }
    pod0_dcs_bootstrap_grace_active() { return 1; }
    set_replica_read_only() {
      if [ "$scenario" = late ] && [ "$1" = runtime-secondary-reconcile ]; then
        touch "$dir/entered"
        await_file flushed
      fi
    }
    query_slave_status_verbose() { echo healthy; }
    slave_status_is_healthy() { return 0; }
    replica_lock_abort_if_syncer_primary() { return 0; }
    lock_remote_root_writes() { :; }
    set_fail_closed_read_only() { :; }
    lock_local_root_writes() { :; }
    prestop_watchdog_log() { :; }
    wait_for_replication_healthy() { echo "unexpected health wait" >> "$dir/actions"; }
    expose_sql_listener_for_safe_role() { :; }
    recover_semisync_slave_health_after_rejoin() { :; }
    local_sql() {
      echo "start-slave-enter" >> "$dir/actions"
      if [ "$scenario" = in-flight ]; then
        touch "$dir/entered"
        await_file lock-busy
        [ -f "$dir/.prestop-fence-started" ] || exit 98
      fi
      echo "start-slave-exit" >> "$dir/actions"
    }
    (
      rc=0
      reconcile_sql_listener_for_syncer_secondary_once || rc=$?
      touch "$dir/reconciled"
      exit "$rc"
    ) &
    replica=$!
    (await_file entered; prestop "$scenario" "") &
    hook=$!
    rc=0
    wait "$replica" || rc=$?
    wait "$hook" && [ "$rc" -eq 1 ]
  )

  It "waits for in-flight START before draining, flushing and sending TERM"
    When call reconcile_during_shutdown in-flight
    The status should be success
    The output should include "replication-op-lock acquired"
    The contents of file "$dir/actions" should equal "start-slave-enter
fence socket
start-slave-exit
stop socket 10
flush socket 5
lookup
0 -TERM 41 42"
    The file "$dir/.prestop-fence-complete" should be exist
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
  End

  It "blocks a reconcile that passed its entry check and resumes after FLUSH"
    When call reconcile_during_shutdown late
    The status should be success
    The output should include "replication-op-lock acquired"
    The contents of file "$dir/actions" should equal "fence socket
stop socket 10
flush socket 5
lookup
0 -TERM 41 42"
    The file "$dir/.prestop-fence-complete" should be exist
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
  End

  slow_change_master() (
    local pos=$1 configure=$2
    (
      if [ "$configure" = setup_replication ]; then
        MARIADB_DATADIR=$dir
        __SOURCED__=1
        . ../scripts/replication-member-join.sh
        primary_sql() { echo "0-1-100"; }
        fail_closed_for_gtid_divergence() { return 1; }
      else
        load_replication_ops
        LOCAL=(local_sql)
        SERVICE_ID=1
        set_replica_read_only() { return 0; }
        query_primary_service_server_id() { echo 2; }
        local_has_user_tables() { return 1; }
        mariadb() { echo "0-1-100"; }
        prestop_watchdog_log() { echo "$*"; }
      fi
      local_sql() {
        case "$*" in
          *"gtid_slave_pos;"*) echo "$pos" ;;
          *"CHANGE MASTER TO"*)
            touch "$dir/entered"
            await_file flushed
            echo change-master-done >> "$dir/actions" ;;
        esac
        # A START in the same batch would still execute after the flush.
        case "$*" in *"START SLAVE"*) echo start-slave >> "$dir/actions" ;; esac
      }
      rc=0
      "$configure" > "$dir/join" 2>&1 || rc=$?
      touch "$dir/reconciled"
      exit "$rc"
    ) &
    join_pid=$!
    (await_file entered; export MARIADB_PRESTOP_REPL_LOCK_WAIT_SECONDS=1; prestop late "") &
    hook=$!
    rc=0
    wait "$join_pid" || rc=$?
    wait "$hook" && [ "$rc" -eq 1 ]
  )

  Context "CHANGE MASTER holds the lock beyond the preStop deadline"
    Parameters
      setup_replication "" "phase: change-master-or-start-io-failed"
      setup_replication "0-1-50" "phase: start-slave-failed"
      configure_replication_from_primary_service_once "" "runtime-secondary-follow-configure-io-failed"
      configure_replication_from_primary_service_once "0-1-50" "runtime-secondary-follow-configure-start-failed"
    End
    It "blocks START in $1 after preStop times out and flushes (GTID '$2')"
      echo prior-decision > "$dir/.replication-divergence-pending"
      When call slow_change_master "$2" "$1"
      The status should be success
      The output should include "replication-op-lock timeout budget=1s"
      The file "$dir/lock-busy" should be exist
      The contents of file "$dir/actions" should equal "fence socket
stop socket 10
flush socket 5
change-master-done
lookup
0 -TERM 41 42"
      The contents of file "$dir/join" should include "$3"
      The contents of file "$dir/.replication-divergence-pending" should equal prior-decision
      The file "$dir/.prestop-fence-started" should be exist
      The file "$dir/.replication-pending" should be exist
      The path "$dir/.replication-ready" should not be exist
    End
  End

  fence_while_waiting() (
    load_replication_ops
    acquire_replication_op_lock 1 || exit 99
    (
      LOCAL=(local_sql)
      local_sql() { touch "$dir/started"; }
      sleep() { touch "$dir/contended"; command sleep "$1"; }
      run_locked_replication_start_sql -e "START SLAVE;"
    ) &
    replica=$!
    await_file contended
    touch "$dir/.prestop-fence-started"
    release_replication_op_lock
    wait "$replica"
  )

  It "rechecks the fence after START waited for the lock"
    When call fence_while_waiting
    The status should equal 1
    The path "$dir/started" should not be exist
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
  End

  lock_timeout() (
    load_replication_ops
    acquire_replication_op_lock 1 || exit 99
    prestop lock-timeout ""
  )

  It "limits lock wait to the remaining two seconds and still drains on timeout"
    When call lock_timeout
    The status should be success
    The output should include "replication-op-lock timeout"
    The contents of file "$dir/actions" should equal "fence socket
stop socket 10
flush socket 5
lookup
90 -TERM 41 42"
    The file "$dir/.prestop-fence-complete" should be exist
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
  End

  entrypoint_shutdown() (
    DATA_DIR=$dir
    MARIADB_PID=42
    eval "$(sed -n '
      /^stop_mariadbd_process() {$/,/^}$/p
      /^prestop_fence_watchdog() {$/,/^}$/p
    ' ../scripts/replication-entrypoint.sh)"
    prestop_watchdog_log() { :; }
    mark_replication_pending() { echo pending; }
    pause_syncer_for_prestop() { echo pause; }
    fence_read_only_for_prestop() { echo fence; }
    kill() { echo "kill $*"; [ "$1" != -0 ] || [ ! -f "$dir/.prestop-fence-started" ]; }
    wait() { echo "wait $*"; }
    sleep() { exit 99; }
    "$@"
  )

  It "only fences in the watchdog and stops polling when the child exits"
    touch "$dir/.prestop-fence-started"
    When call entrypoint_shutdown prestop_fence_watchdog
    The status should be success
    The output should equal "pending
pause
fence
kill -0 42"
  End

  It "waits for the managed child on listener rebind without escalating"
    When call entrypoint_shutdown stop_mariadbd_process rebind
    The status should be success
    The output should equal "kill -0 42
kill -TERM 42
wait 42"
  End

  Context "semisync rejoin health recovery"
    semisync_rejoin_publish() (
      load_replication_ops
      SOCK="$dir/mysqld.sock"
      MARIADB_ROOT_USER=root
      MARIADB_ROOT_PASSWORD=secret
      MARIADB_REPL_START_SQL_TIMEOUT=1
      MARIADB_REPL_OP_LOCK_WAIT_SECONDS=1
      export dir scenario="$1"
      cat > "$dir/mariadb" <<'SH'
#!/bin/sh
for sql do :; done
case "$sql" in
  "SELECT @@global.rpl_semi_sync_slave_enabled;") echo 1 ;;
  "SHOW STATUS LIKE 'Rpl_semi_sync_slave_status';") echo "Rpl_semi_sync_slave_status OFF" ;;
  "START SLAVE;") echo Yes > "$dir/io" ;;
  "STOP SLAVE IO_THREAD;")
    echo No > "$dir/io"
    if [ "$scenario" = stop-timeout ]; then exec sleep 3; fi
    ;;
  "START SLAVE IO_THREAD;")
    [ "$scenario" != start-sql-error ] || exit 1
    if [ "$scenario" != io-unhealthy ]; then echo Yes > "$dir/io"; fi
    ;;
  'SHOW SLAVE STATUS\G')
    echo "Slave_IO_Running: $(cat "$dir/io")"
    echo "Slave_SQL_Running: Yes"
    echo "Last_IO_Errno: 0"
    echo "Last_SQL_Errno: 0"
    ;;
esac
SH
      chmod +x "$dir/mariadb"
      export PATH="$dir:$PATH"
      LOCAL=("$dir/mariadb")
      sleep() {
        case "$1" in
          *[!0-9]*) command sleep "$1" ;;
          *) SECONDS=$((SECONDS + $1)) ;;
        esac
      }
      if [ "$scenario" = start-lock-busy ]; then
        # Hand the lock to a competing process between STOP and START.
        release_replication_op_lock() {
          exec 6<&-
          [ "$(cat "$dir/io")" = No ] || return 0
          (
            exec 6<>"$dir/.replication-op.lock"
            flock -n 6 || exit 1
            touch "$dir/locked"
            exec sleep 10
          ) >/dev/null 2>&1 &
          holder=$!
          trap 'kill "$holder" 2>/dev/null || :; wait "$holder" || :' EXIT
          await_file locked
        }
      fi
      keep_replica_pending_until_healthy() { return 0; }
      set_replica_read_only() { return 0; }
      expose_sql_listener_for_safe_role() { return 0; }
      wait_for_replication_healthy() { return 0; }
      publish_replica_after_rejoin_ready rejoin
    )

    It "publishes a healthy replica when only semisync stays OFF"
      rm -f "$dir/.replication-ready"
      touch "$dir/.replication-pending"
      When call semisync_rejoin_publish degraded-semisync-off
      The status should be success
      The output should include "WARNING: Rpl_semi_sync_slave_status still OFF after IO thread restart"
      The file "$dir/.replication-ready" should be exist
      The file "$dir/.sql-listener-ready" should be exist
      The path "$dir/.replication-pending" should not be exist
    End

    Parameters
      stop-timeout
      start-lock-busy
      start-sql-error
      io-unhealthy
    End
    It "keeps replication pending on $1"
      When call semisync_rejoin_publish "$1"
      The status should equal 1
      The output should not include "WARNING: Rpl_semi_sync_slave_status still OFF"
      The file "$dir/.replication-pending" should be exist
      The path "$dir/.replication-ready" should not be exist
    End
  End

  load_listener_ops() {
    DATA_DIR=$dir
    eval "$(sed -n '
      /^wait_for_mariadb_local() {$/,/^}$/p
      /^mark_replication_pending() {$/,/^}$/p
      /^stop_mariadbd_process() {$/,/^}$/p
      /^wait_or_stop_mariadbd_for_prestop() {$/,/^}$/p
      /^expose_sql_listener_for_safe_role() {$/,/^}$/p
      /^expose_sql_listener_for_primary_role() {$/,/^}$/p
    ' ../scripts/replication-entrypoint.sh)"
  }

  rebind_with_live_prestop() (
    load_listener_ops
    unset MARIADB_PID
    prestop_watchdog_log() { :; }
    LOCAL=(local_sql)
    local_sql() { [ -f "$dir/replicating" ]; }
    start_mariadbd_process() {
      (
        trap 'if [ ! -f "$dir/flushed" ]; then touch "$dir/killed_before_drain"; fi
              echo TERM >> "$dir/order"; exit 0' TERM
        touch "$dir/listening"
        for ((i=0; i<250; i++)); do command sleep 0.02; done
      ) &
      MARIADB_PID=$!
      trap 'kill "$MARIADB_PID" 2>/dev/null || :
            wait "$MARIADB_PID" 2>/dev/null || :
            if [ -n "${hook:-}" ]; then wait "$hook"; fi' EXIT
    }
    # Replication starts during the first failed SELECT's retry interval.
    sleep() {
      if [ -n "${hook:-}" ]; then command sleep "$@"; return; fi
      await_file listening
      touch "$dir/replicating"
      MARIADB_DATADIR="$dir" sh -s -- "$MARIADB_PID" <<'SH' &
server=$1
pidof() { kill -0 "$server" 2>/dev/null && echo "$server"; }
timeout() {
  case "$8" in
    "SET GLOBAL read_only = "*) touch "$DATA_DIR/fencing"; sleep 0.5 ;;
    "STOP SLAVE;") echo STOP >> "$DATA_DIR/order" ;;
    *"FLUSH ENGINE LOGS;"*) echo FLUSH >> "$DATA_DIR/order"; touch "$DATA_DIR/flushed" ;;
  esac
}
. ../scripts/replication-prestop.sh
SH
      hook=$!
      await_file fencing
    }
    expose_sql_listener_for_safe_role rebind
  )

  It "lets preStop drain replication before TERM when SQL becomes ready during rebind"
    When call rebind_with_live_prestop
    The status should equal 1
    The output should include "replication-op-lock acquired"
    The path "$dir/killed_before_drain" should not be exist
    The contents of file "$dir/order" should equal "STOP
FLUSH
TERM"
    The file "$dir/.prestop-fence-complete" should be exist
  End

  rebind_with_missed_pid() (
    load_listener_ops
    unset MARIADB_PID
    prestop_watchdog_log() { :; }
    LOCAL=(false)
    start_mariadbd_process() {
      (
        trap 'echo TERM >> "$dir/order"; exit 0' TERM
        touch "$dir/listening"
        for ((i=0; i<100; i++)); do sleep 0.02; done
        touch "$dir/survived_without_term"
      ) &
      MARIADB_PID=$!
      await_file listening
      MARIADB_DATADIR="$dir" sh -s <<'SH' &
pidof() { return 1; }
timeout() {
  case "$8" in
    "SET GLOBAL read_only = "*) touch "$DATA_DIR/fencing"; sleep 0.5 ;;
  esac
}
. ../scripts/replication-prestop.sh
SH
      hook=$!
      trap 'if kill -0 "$MARIADB_PID" 2>/dev/null; then
              touch "$dir/still_alive_at_exit"
              kill -KILL "$MARIADB_PID" 2>/dev/null || :
              wait "$MARIADB_PID" 2>/dev/null || :
            fi
            wait "$hook"' EXIT
      await_file fencing
    }
    expose_sql_listener_for_safe_role rebind
  )

  It "stops the child when preStop misses its PID and completes during the wait"
    When call rebind_with_missed_pid
    The status should equal 1
    The output should include "mariadbd pid not found before term"
    The file "$dir/.prestop-fence-complete" should be exist
    The path "$dir/survived_without_term" should not be exist
    The contents of file "$dir/order" should equal "TERM"
    The path "$dir/still_alive_at_exit" should not be exist
  End

  rebind_during_prestop() (
    load_listener_ops
    MARIADB_PID=42
    prestop_watchdog_log() { echo "$*"; }
    open_ha_startup_gate() { :; }
    child_alive=yes
    kill() {
      if [ "$*" = "-0 43" ]; then [ "$child_alive" = yes ]; return; fi
      [ "$1" = -0 ] || echo "kill $*"
    }
    sleep() {
      echo "sleep $1"
      case "$1" in
        2) touch "$DATA_DIR/.prestop-fence-started" ;;
        0.2) child_alive=no ;;
      esac
    }
    if [ "${2:-}" = startup ]; then
      wait() { echo "wait $1"; }
      start_mariadbd_process() { echo "start $1"; MARIADB_PID=43; }
      wait_for_mariadb_local() { touch "$DATA_DIR/.prestop-fence-started"; return 1; }
    elif [ "${2:-}" = ready-after-fence ]; then
      LOCAL=(local_sql)
      local_sql() { [ "$1" = -e ] && [ "$2" = "SELECT 1" ] && [ -f "$DATA_DIR/.prestop-fence-started" ]; }
      wait() { echo "wait $1"; }
      start_mariadbd_process() { echo "start $1"; MARIADB_PID=43; }
      set_fail_closed_read_only() { :; }
      lock_local_root_writes() { :; }
      reset_semisync_master_ack_receiver_if_enabled() { :; }
      ensure_semisync_primary_role() { :; }
      set_primary_read_write() { :; }
    else
      wait() { echo "wait $1"; touch "$DATA_DIR/.prestop-fence-started"; }
      start_mariadbd_process() { echo "unexpected start $*"; exit 99; }
    fi
    "$1" rebind
  )

  Parameters
    "expose_sql_listener_for_safe_role"
    "expose_sql_listener_for_primary_role"
  End
  It "$1 stays pending when preStop begins during shutdown"
    When call rebind_during_prestop "$1"
    The status should equal 1
    The output should include "stop-mariadbd label="
    The output should include "wait 42"
    The output should include "reason=prestop-fence-started"
    The output should not include "unexpected start"
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
    The path "$dir/.sql-listener-ready" should not be exist
  End

  It "$1 waits for the new child if preStop interrupts listener startup"
    When call rebind_during_prestop "$1" startup
    The status should equal 1
    The output should include "start 0.0.0.0"
    The output should not include "kill -TERM 43"
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
    The path "$dir/.sql-listener-ready" should not be exist
  End

  It "$1 waits when SQL becomes ready after preStop sets the fence"
    When call rebind_during_prestop "$1" ready-after-fence
    The status should equal 1
    The output should include "start 0.0.0.0"
    The output should include "sleep 2"
    The output should include "connection-wait-exit reason=prestop-fence-started"
    The output should not include "kill -TERM 43"
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
    The path "$dir/.sql-listener-ready" should not be exist
  End

  It "$1 stops a remaining child after preStop completes"
    touch "$dir/.prestop-fence-complete"
    When call rebind_during_prestop "$1" startup
    The status should equal 1
    The output should include "kill -TERM 43
wait 43"
    The file "$dir/.replication-pending" should be exist
    The path "$dir/.replication-ready" should not be exist
    The path "$dir/.sql-listener-ready" should not be exist
  End
End
