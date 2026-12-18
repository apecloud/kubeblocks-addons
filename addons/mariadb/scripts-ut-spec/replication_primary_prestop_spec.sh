# shellcheck shell=bash

Describe "MariaDB primary write publication during preStop"
  setup() {
    DATA_DIR=$(mktemp -d)
    touch "$DATA_DIR/.remote-root-fence-role"
    LOCAL=(open_writes)
    # Load only the promotion path, without starting MariaDB.
    eval "$(sed -n '
      /^primary_write_gates_ready() {$/,/^}$/p
      /^fail_primary_read_write_gate() {$/,/^}$/p
      /^set_primary_read_write() {$/,/^}$/p
    ' "${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh")"
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  prestop_watchdog_log() { :; }
  unlock_local_root_writes() { :; }
  unlock_remote_root_writes() { :; }
  open_writes() {
    [ "$2" = "SET GLOBAL read_only = $unlock_value;" ] || return 1
    read_only=OFF
  }
  primary_internal_root_write_ready() {
    # Inject preStop after the unlock, while the write probe is succeeding.
    touch "$DATA_DIR/.prestop-fence-started"
  }
  lock_remote_root_writes() { remote_lock="$1"; }
  set_fail_closed_read_only() { read_only=ON; }
  lock_local_root_writes() { local_lock="$1"; }

  Parameters
    "0"
    "'OFF'"
  End
  It "re-locks writes and withholds readiness if preStop starts after read_only = $1"
    unlock_value="$1"
    When call set_primary_read_write promote
    The status should equal 1
    The file "$DATA_DIR/.prestop-fence-started" should be exist
    The path "$DATA_DIR/.primary-read-write-ready" should not be exist
    The file "$DATA_DIR/.remote-root-fence-role" should be exist
    The variable read_only should equal ON
    The variable remote_lock should equal "promote-prestop-fence-started"
    The variable local_lock should equal "promote-prestop-fence-started"
  End
End
