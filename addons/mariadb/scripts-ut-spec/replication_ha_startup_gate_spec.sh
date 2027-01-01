# shellcheck shell=bash

Describe "MariaDB replication HA startup gate"
  CHART="${SHELLSPEC_CWD:?}/addons/mariadb"
  ENTRYPOINT="$CHART/scripts/replication-entrypoint.sh"

  # Sourcing the whole entrypoint would initialize the data directory and start MariaDB.
  entrypoint_function() {
    awk -v signature="$1() {" '
      $0 == signature { inside = 1 }
      inside { print }
      inside && /^}$/ { exit }
    ' "$ENTRYPOINT"
  }

  rendered_gate_file() {
    helm template test "$CHART" -s templates/cmpd-replication.yaml | awk '
      /^    containers:$/ { containers = 1 }
      containers && /^      - name:/ { mariadb = ($3 == "mariadb"); env = 0 }
      mariadb && /^        [^ ]/ { env = ($1 == "env:") }
      env && $0 == "          - name: KB_MARIADB_HA_STARTUP_GATE_FILE" {
        getline
        if ($1 == "value:") print $2
      }
    '
  }

  It "renders the container-local gate file in the mariadb container env"
    When call rendered_gate_file
    The output should equal '"/tmp/.syncer-ha-ready"'
  End

  reset_before_bootstrap() {
    awk '
      /^HA_STARTUP_GATE_FILE=/ && index($0, "${KB_MARIADB_HA_STARTUP_GATE_FILE:-}") { env = NR }
      index($0, "rm -f \"${HA_STARTUP_GATE_FILE}\"") { reset = NR }
      /^start_mariadbd_process "127.0.0.1" "bootstrap-local-only"/ { start = NR; exit }
      END { exit !(env && env < reset && reset < start) }
    ' "$ENTRYPOINT"
  }

  It "clears the gate before the first local-only bootstrap"
    When call reset_before_bootstrap
    The status should be success
  End

  primary_gate_order() {
    entrypoint_function expose_sql_listener_for_primary_role | awk '
      /if .*\.prestop-fence-started/ { guard = NR }
      guard && !guard_end && /^  fi$/ { guard_end = NR; next }
      guard_end && !first && !/^[[:space:]]*(#|$)/ { first = NR }
      index($0, "open_ha_startup_gate \"primary-path-${label}\"") { gate = NR }
      /^  stop_mariadbd_process / { stop = NR; exit }
      END { exit !(guard_end && gate && first == gate && gate < stop) }
    '
  }

  It "opens the primary gate just after the preStop guard and before stopping mariadbd"
    When call primary_gate_order
    The status should be success
  End

  watcher_start_order() {
    awk '
      /^set_fail_closed_read_only "startup-before-role-decision"/ { lock = NR }
      /^PRIMARY_SID=/ && !sid { sid = NR }
      /^SLAVE_STATUS=/ { status = NR }
      /^start_ha_startup_gate_watcher$/ && !watch { watch = NR }
      index($0, "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then") == 1 { branch = NR; exit }
      END { exit !(lock && lock < sid && sid < status && status < watch && watch < branch) }
    ' "$ENTRYPOINT"
  }

  It "starts the watcher after the defensive lock and both probes, before role selection"
    When call watcher_start_order
    The status should be success
  End

  replica_gate_order() {
    awk '
      index($0, "elif [ -n \"${PRIMARY_SID}\" ] || [ \"${POD_INDEX}\" -gt 0 ]") == 1 { replica = 1 }
      replica && /^else$/ { done = 1; exit }
      !replica || /^[[:space:]]*#/ { next }
      /open_ha_startup_gate/ { opened = 1 }
      index($0, "if [ -z \"${LOCAL_GTID}\" ]; then") { fresh = 1 }
      fresh && /CHANGE MASTER TO/ { change = NR }
      fresh && /MASTER_USE_GTID=slave_pos,/ { gtid = NR }
      fresh && /START SLAVE IO_THREAD;/ { fresh = 0 }
      END { exit !(done && !opened && change && change < gtid) }
    ' "$ENTRYPOINT"
  }

  It "keeps the replica gate closed while configuring fresh replication with slave_pos"
    When call replica_gate_order
    The status should be success
  End

  Describe "entrypoint functions"
    setup() {
      DATA_DIR=$(mktemp -d)
      HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
      unset SYNCER_DCS_LEADER_CONFIGMAP_NAME KB_CLUSTER_COMP_NAME CLUSTER_COMPONENT_NAME
      unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE POD_NAMESPACE POD_NAME
      unset CLUSTER_NAME COMPONENT_NAME CLUSTER_NAMESPACE CLUSTER_DOMAIN _peer_primary_seen _no_primary_iters
      eval "$(entrypoint_function open_ha_startup_gate)"
      eval "$(entrypoint_function ha_startup_gate_is_closed)"
      eval "$(entrypoint_function local_health_check_schema_count_is)"
      eval "$(entrypoint_function syncer_dcs_leader_status)"
      eval "$(entrypoint_function query_dcs_leader)"
      eval "$(entrypoint_function reconcile_pod0_ha_startup_gate_without_primary)"
      eval "$(entrypoint_function ha_startup_gate_watch_once)"
      eval "$(entrypoint_function start_ha_startup_gate_watcher)"
    }
    cleanup() { rm -rf "${DATA_DIR:?}"; }
    BeforeEach "setup"
    AfterEach "cleanup"

    prestop_watchdog_log() { echo "$*" >> "$DATA_DIR/watchdog.log"; }
    expect_rc() {
      local expected="$1" rc=0
      shift
      "$@" || rc=$?
      [ "$rc" -eq "$expected" ]
    }

    check_schema_query() {
      INTERNAL_LOCAL=("$DATA_DIR/mariadb")
      cat > "$DATA_DIR/mariadb" <<'EOF'
#!/bin/sh
[ "$1" = "-e" ] || exit 2
[ "$2" = "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='kubeblocks' AND TABLE_NAME='kb_health_check';" ] || exit 2
printf ' \t%s\r\n' "$COUNT"
exit "${QUERY_RC:-0}"
EOF
      chmod +x "$DATA_DIR/mariadb"
      COUNT=1 expect_rc 0 local_health_check_schema_count_is 1 &&
        COUNT=0 expect_rc 1 local_health_check_schema_count_is 1 &&
        COUNT='' expect_rc 1 local_health_check_schema_count_is 1 &&
        COUNT=11 expect_rc 1 local_health_check_schema_count_is 1 &&
        COUNT=1 QUERY_RC=1 expect_rc 1 local_health_check_schema_count_is 1
    }

    It "accepts only a successful local table count of exactly one"
      When call check_schema_query
      The status should be success
    End

    check_gate_open() {
      HA_STARTUP_GATE_FILE="" open_ha_startup_gate disabled || return 1
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1
      open_ha_startup_gate primary-path-test || return 1
      [ -f "$HA_STARTUP_GATE_FILE" ] || return 1
      open_ha_startup_gate repeated
    }

    It "ignores a disabled gate and creates and logs an enabled gate only once"
      When call check_gate_open
      The status should be success
      The output should equal "ha-startup-gate-open reason=primary-path-test"
      The contents of file "$DATA_DIR/watchdog.log" should equal "ha-startup-gate-open reason=primary-path-test"
    End

    It "lets pod-0 reconcile an empty DCS leader without a heartbeat table"
      POD_INDEX=0
      timeout() { echo "Leader configmap exists but leader is empty."; return 1; }
      local_health_check_schema_count_is() { [ "$1" = 0 ]; }
      When call reconcile_pod0_ha_startup_gate_without_primary
      The status should be success
      The file "$HA_STARTUP_GATE_FILE" should be exist
      The output should equal "ha-startup-gate-open reason=pod0-no-primary-dcs-reconcile"
    End

    check_pod0_gate_exclusions() {
      local_health_check_schema_count_is() { [ "$schema" = no ] && [ "$1" = 0 ]; }
      POD_INDEX=1 schema=no
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      POD_INDEX=0 schema=yes
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      schema=no
      touch "$DATA_DIR/master.info"
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      rm "$DATA_DIR/master.info"
      touch "$DATA_DIR/.prestop-fence-started"
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      rm "$DATA_DIR/.prestop-fence-started"
      _peer_primary_seen=true
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      _peer_primary_seen=false

      CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=ns SYNCERCTL_BIN=mock-syncerctl
      _no_primary_iters=2
      timeout() {
        case "$*" in
          "3 mock-syncerctl dcs-leader-status --configmap db-mariadb-leader -n ns")
            printf '%s\r\n  ' "$dcs_message"; return "$dcs_status" ;;
          "3 mock-syncerctl --port 3601 --host db-mariadb-1.db-mariadb-headless.ns.svc.cluster.local getrole")
            if [ "$peer_status" = 255 ]; then exec >&2; fi
            printf '%s\r\n' "$peer_reply"; return "$peer_status" ;;
          *) return 99 ;;
        esac
      }
      dcs_status=1 dcs_message="syncer DCS leader configmap db-mariadb-leader is not found."
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      dcs_status=2 dcs_message="failed to query syncer DCS leader configmap db-mariadb-leader"
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      dcs_status=124 dcs_message=""
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      dcs_status=0 dcs_message="syncer DCS leader configmap db-mariadb-leader exists with leader db-mariadb-1."
      peer_reply="mariadb primary promotion in progress" peer_status=255
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      [ "$_peer_primary_seen" = true ] || return 1
      dcs_status=1 dcs_message="Leader configmap exists but leader is empty."
      reconcile_pod0_ha_startup_gate_without_primary || return 1
      _peer_primary_seen=false
      dcs_status=0 dcs_message="Leader configmap exists with leader db-mariadb-1."
      peer_reply=primary peer_status=0
      reconcile_pod0_ha_startup_gate_without_primary
    }

    It "keeps the gate closed on replicas, during preStop, on DCS errors or with a live or promoting peer"
      When call check_pod0_gate_exclusions
      The status should be success
      The variable _peer_primary_seen should equal true
      The output should be blank
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The file "$DATA_DIR/watchdog.log" should not be exist
    End

    It "allows the local DCS leader to finish its first promotion after a restart"
      POD_INDEX=0 KB_CLUSTER_NAME=db KB_COMP_NAME=mariadb KB_NAMESPACE=ns
      SYNCER_DCS_LEADER_CONFIGMAP_NAME=custom SYNCERCTL_BIN=mock-syncerctl
      local_health_check_schema_count_is() { [ "$1" = 0 ]; }
      timeout() {
        [ "$*" = "3 mock-syncerctl dcs-leader-status --configmap custom -n ns" ] || return 99
        printf 'syncer DCS leader configmap custom exists with leader db-mariadb-0.\r\n  '
      }
      When call reconcile_pod0_ha_startup_gate_without_primary
      The status should be success
      The file "$HA_STARTUP_GATE_FILE" should be exist
      The output should equal "ha-startup-gate-open reason=pod0-no-primary-dcs-reconcile"
    End

    It "keeps the gate closed if the heartbeat query fails"
      POD_INDEX=0
      INTERNAL_LOCAL=(false)
      timeout() {
        if [ "$2" = false ]; then return 1; fi
        echo "Leader configmap exists but leader is empty."
        return 1
      }
      When call reconcile_pod0_ha_startup_gate_without_primary
      The status should be success
      The file "$HA_STARTUP_GATE_FILE" should not be exist
    End

    check_watch_once() {
      local_health_check_schema_count_is() { return "$schema_rc"; }
      schema_rc=1 expect_rc 1 ha_startup_gate_watch_once || return 1
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1
      schema_rc=0 expect_rc 0 ha_startup_gate_watch_once
    }

    It "keeps waiting for a missing table and opens the gate once it exists"
      When call check_watch_once
      The status should be success
      The file "$HA_STARTUP_GATE_FILE" should be exist
      The output should equal "ha-startup-gate-open reason=local-health-check-schema-present"
    End

    check_fenced_gate() {
      touch "$DATA_DIR/.prestop-fence-started"
      local_health_check_schema_count_is() { return 0; }
      expect_rc 1 open_ha_startup_gate primary-path-test || return 1
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1
      expect_rc 1 ha_startup_gate_watch_once
    }

    It "refuses both primary and schema-based gate opens during preStop"
      When call check_fenced_gate
      The status should be success
      The output should be blank
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The contents of file "$DATA_DIR/watchdog.log" should include "skip-ha-startup-gate-open label=primary-path-test reason=prestop-fence-started"
      The contents of file "$DATA_DIR/watchdog.log" should include "skip-ha-startup-gate-open label=local-health-check-schema-present reason=prestop-fence-started"
    End

    run_watcher() {
      start_ha_startup_gate_watcher
      wait "$!"
    }

    It "exits without querying the heartbeat table when preStop already started"
      touch "$DATA_DIR/.prestop-fence-started"
      local_health_check_schema_count_is() { touch "$DATA_DIR/queried"; }
      When call run_watcher
      The status should be success
      The output should be blank
      The file "$DATA_DIR/queried" should not be exist
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The file "$DATA_DIR/watchdog.log" should not be exist
    End

    It "exits without opening the gate when preStop starts during the heartbeat table query"
      local_health_check_schema_count_is() { touch "$DATA_DIR/.prestop-fence-started"; return 0; }
      When call run_watcher
      The status should be success
      The output should be blank
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The contents of file "$DATA_DIR/watchdog.log" should equal "skip-ha-startup-gate-open label=local-health-check-schema-present reason=prestop-fence-started"
    End
  End
End
