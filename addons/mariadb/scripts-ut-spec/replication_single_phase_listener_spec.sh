# shellcheck shell=bash

Describe "MariaDB replication startup and SQL listener"
  CHART="${SHELLSPEC_CWD:?}/addons/mariadb"
  ENTRYPOINT="$CHART/scripts/replication-entrypoint.sh"

  # Never source the complete entrypoint. Its top-level code starts MariaDB.
  entrypoint_function() {
    awk -v signature="$1() {" '
      $0 == signature { inside = 1 }
      inside { print }
      inside && /^}$/ { exit }
    ' "$ENTRYPOINT"
  }

  load_functions() {
    local name body
    for name in "$@"; do
      body=$(entrypoint_function "$name")
      [ -n "$body" ] || return 1
      eval "$body"
    done
  }

  setup() { DATA_DIR=$(mktemp -d); }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"
  prestop_watchdog_log() { echo "$*" >> "$DATA_DIR/watchdog.log"; }

  Describe "startup when the primary service routes to this pod"
    query_local_syncer_role() { echo "$ROLE"; }
    check_role_matrix() {
      load_functions startup_self_primary_confirmed || return 1
      ROLE=primary startup_self_primary_confirmed || return 1
      ROLE=secondary startup_self_primary_confirmed && return 1
      ROLE="" startup_self_primary_confirmed && return 1
      touch "$DATA_DIR/master.info"
      ROLE=primary startup_self_primary_confirmed && return 1
      ROLE=secondary startup_self_primary_confirmed && return 1
      ROLE="" startup_self_primary_confirmed && return 1
      return 0
    }

    It "requires a primary decision and no master.info"
      When call check_role_matrix
      The status should be success
    End

    self_route_guard() {
      awk '
        $0 == "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then" { branch = NR }
        branch && /if startup_self_primary_confirmed; then/ { guard = NR }
        branch && /expose_sql_listener_for_primary_role "primary-service-route"/ { publish = NR }
        branch && /^  elif .*syncer_dcs_leader_configmap_absent/ { bootstrap = NR }
        branch && /^elif / { exit }
        END { exit !(branch && branch < guard && guard < publish && publish < bootstrap) }
      ' "$ENTRYPOINT"
    }

    It "checks the startup role inside the first branch before publishing"
      When call self_route_guard
      The status should be success
    End

    run_self_route() {
      local PRIMARY_SID=1 SERVICE_ID=1 POD_INDEX="$1" ROLE="$2" dcs="$3" publish_rc="${4:-0}"
      local SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45
      HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
      load_functions startup_self_primary_confirmed publish_default_pod0_primary \
        mark_replication_ready mark_replication_pending open_ha_startup_gate || return 1
      date() { echo 100; }
      syncer_dcs_leader_configmap_absent() { [ "$dcs" = absent ]; }
      expose_sql_listener_for_primary_role() { echo "$1" > "$DATA_DIR/expose"; return "$publish_rc"; }
      eval "$(awk '
        $0 == "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then" { branch = 1 }
        branch && /^elif / { print "fi"; exit }
        branch { print }
      ' "$ENTRYPOINT")"
    }

    It "publishes a confirmed primary without starting grace"
      When call run_self_route 1 primary present
      The status should be success
      The output should include "Starting as primary"
      The contents of file "$DATA_DIR/expose" should equal "primary-service-route"
      The path "$DATA_DIR/.replication-ready" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "starts pod-0 grace only after the default primary is published"
      When call run_self_route 0 secondary absent
      The status should be success
      The output should include "Starting as primary by default"
      The contents of file "$DATA_DIR/expose" should equal "default-pod0-primary"
      The path "$DATA_DIR/.replication-ready" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 145
    End

    It "leaves pod-0 pending without grace on a failed default publish"
      When call run_self_route 0 secondary absent 1
      The status should be success
      The output should include "Default pod-0 primary publish failed"
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "keeps pod-0 pending if absence of the DCS ConfigMap is not confirmed"
      When call run_self_route 0 secondary present
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The contents of file "$DATA_DIR/watchdog.log" should include "startup-self-route-unconfirmed"
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "never bootstraps a replica with master.info"
      touch "$DATA_DIR/master.info"
      When call run_self_route 0 primary absent
      The status should be success
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
    End

    It "does not let another pod bootstrap even with no DCS ConfigMap"
      When call run_self_route 1 "" absent
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
    End

    It "opens the HA gate but keeps a former primary pending when master.info is absent"
      When call run_self_route 1 "" present
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The file "$HA_STARTUP_GATE_FILE" should be exist
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End

    It "leaves the HA gate to the schema watcher on an unconfirmed replica with master.info"
      touch "$DATA_DIR/master.info"
      When call run_self_route 1 "" present
      The status should be success
      The output should equal ""
      The path "$HA_STARTUP_GATE_FILE" should not be exist
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End
End
