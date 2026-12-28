# shellcheck shell=bash

Describe "MariaDB replication bootstrap"
  entrypoint=../scripts/replication-entrypoint.sh
  setup() {
    DATA_DIR=$(mktemp -d)
    POD_NAME=mariadb-1
    SERVICE_ID=2
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach setup
  AfterEach cleanup

  configure_log_error() {
    mkdir -p "$DATA_DIR/runtime-overrides.d"
    printf '[mysqld]\nlog_error = %s/user-error.log\n' "$DATA_DIR" > "$DATA_DIR/runtime-overrides.d/log_error.cnf"
  }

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
    The output should not include "--tc-heuristic-recover"
    The contents of file "$DATA_DIR/user-error.log" should equal "started"
  End

  bootstrap() (
    eval "$(sed -n '
      /^mark_replication_pending() {$/,/^}$/p
      /^stop_mariadbd_process() {$/,/^}$/p
      /^wait_or_stop_mariadbd_for_prestop() {$/,/^}$/p
    ' "$entrypoint")"
    prestop_watchdog_log() { :; }
    start_mariadbd_process() { echo "$*"; MARIADB_PID=41; PRESTOP_WATCHDOG_PID=42; }
    wait_for_mariadb_local() {
      if [ "${fenced:-}" = yes ]; then
        touch "$DATA_DIR/.prestop-fence-started"
      fi
      return 1
    }
    wait_for_internal_local_admin() { echo ready; }
    child_alive=yes
    kill() {
      if [ "$*" = "-0 41" ]; then [ "$child_alive" = yes ]; return; fi
      [ "$1" = -0 ] || echo "kill $*"
    }
    sleep() {
      if [ "${late_failure:-}" = yes ]; then
        touch "$DATA_DIR/.prestop-fence-failed"
      else
        child_alive=no
      fi
    }
    wait() {
      echo "wait $*"
      if [ "$1" = 41 ]; then return 17; fi
    }
    eval "$(sed -n '/^start_mariadbd_process "127.0.0.1" "bootstrap-local-only"$/,/^wait_for_internal_local_admin /p' "$entrypoint")"
  )

  It "reaps the watchdog and returns the original startup failure without retrying"
    When call bootstrap
    The status should equal 17
    The output should equal "127.0.0.1 bootstrap-local-only
wait 41
kill 42
wait 42"
  End

  It "waits for preStop to stop the local server and reaps the watchdog"
    fenced=yes
    When call bootstrap
    The status should equal 1
    The output should not include "kill -TERM 41"
    The output should include "kill 42
wait 42"
    The file "$DATA_DIR/.replication-pending" should be exist
  End

  It "stops the child and reaps the watchdog when preStop fails during the wait"
    fenced=yes
    late_failure=yes
    When call bootstrap
    The status should equal 1
    The output should include "kill -TERM 41
wait 41
kill 42
wait 42"
    The file "$DATA_DIR/.prestop-fence-failed" should be exist
    The file "$DATA_DIR/.replication-pending" should be exist
  End

  It "stops a remaining local server and reaps the watchdog after preStop completes"
    touch "$DATA_DIR/.prestop-fence-complete"
    fenced=yes
    When call bootstrap
    The status should equal 1
    The output should equal "127.0.0.1 bootstrap-local-only
kill -TERM 41
wait 41
kill 42
wait 42"
    The file "$DATA_DIR/.replication-pending" should be exist
  End
End
