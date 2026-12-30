# shellcheck shell=bash

Describe "MariaDB existing primary listener reconciliation"
  setup() {
    DATA_MOUNT=$(mktemp -d)
    DATA_DIR="${DATA_MOUNT}/data"
    mkdir -p "$DATA_DIR"
    touch "$DATA_MOUNT/.sql-listener-ready" "$DATA_MOUNT/.primary-read-write-ready"
    repairs=""
    eval "$(sed -n '/^reconcile_sql_listener_for_syncer_primary_once() {$/,/^}$/p' "${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh")"
  }
  cleanup() { rm -rf "${DATA_MOUNT:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  query_local_syncer_role() { echo primary; }
  mariadbd_listen_on_all_interfaces() { return 0; }
  prestop_watchdog_log() { :; }
  mark_replication_ready() { :; }
  expose_sql_listener_for_primary_role() { repairs="${repairs}$1"; }

  It "repairs a primary listener when the engine still has master.info"
    printf '%s' primary > "$DATA_MOUNT/.remote-root-fence-role"
    touch "$DATA_DIR/master.info"
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should equal 0
    The variable repairs should equal "syncer-promoted-primary-existing-listener"
  End

  Parameters
    "absent" "missing" ""
    "marker" "primary" ""
    "marker" "secondary" "syncer-promoted-primary-existing-listener"
    "marker" "" "syncer-promoted-primary-existing-listener"
    "marker" "primary-extra" "syncer-promoted-primary-existing-listener"
    "marker" "primary\n" "syncer-promoted-primary-existing-listener"
    "marker" "pri\0mary" "syncer-promoted-primary-existing-listener"
  End
  It "checks for drift with fence marker '$2'"
    if [ "$1" = marker ]; then
      printf '%b' "$2" > "$DATA_MOUNT/.remote-root-fence-role"
    fi
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should equal 0
    The variable repairs should equal "$3"
  End
End
