# shellcheck shell=bash

Describe "MariaDB existing primary listener reconciliation"
  setup() {
    DATA_DIR=$(mktemp -d)
    touch "$DATA_DIR/.sql-listener-ready" "$DATA_DIR/.primary-read-write-ready"
    repairs=""
    eval "$(sed -n '/^reconcile_sql_listener_for_syncer_primary_once() {$/,/^}$/p' "${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh")"
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  resume_pending_syncer_ha() { :; }
  query_local_syncer_role() { echo primary; }
  mariadbd_listen_on_all_interfaces() { return 0; }
  prestop_watchdog_log() { :; }
  mark_replication_ready() { :; }
  expose_sql_listener_for_primary_role() { repairs="${repairs}$1"; }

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
      printf '%b' "$2" > "$DATA_DIR/.remote-root-fence-role"
    fi
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should equal 0
    The variable repairs should equal "$3"
  End
End
