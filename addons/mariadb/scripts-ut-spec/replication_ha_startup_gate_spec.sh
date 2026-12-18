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
      index($0, "elif [ -n \"${PRIMARY_SID}\" ] || [ \"${POD_INDEX}\" -gt 0 ]; then") == 1 { replica = 1 }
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

  health_table_writes() {
    # Historical comments describe the removed repair SQL. Only check active statements.
    awk '!/^[[:space:]]*#/' "$ENTRYPOINT" | tr '\n' ' ' |
      grep -Eiq '(CREATE[[:space:]]+TABLE|DELETE|INSERT)[^;]*kb_health_check'
  }

  It "leaves heartbeat table creation and writes to syncer"
    When call health_table_writes
    The status should equal 1
  End

  pod0_grace_order() {
    awk '
      /^POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0$/ { init = NR; next }
      /if expose_sql_listener_for_primary_role "default-pod0-primary"; then/ { publish = NR }
      publish && /^    mark_replication_ready$/ { ready = NR }
      /^[[:space:]]*POD0_DCS_BOOTSTRAP_GRACE_UNTIL=/ {
        assignments++
        if (index($0, "$(( $(date +%s) + SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS ))")) deadline = NR
      }
      publish && !failure && /^  else$/ { failure = NR }
      /^wait_for_mariadbd_with_role_reconcile$/ { runtime = NR }
      END { exit !(init && init < publish && publish < ready && ready < deadline &&
                   deadline < failure && failure < runtime && assignments == 1) }
    ' "$ENTRYPOINT"
  }

  It "starts the grace period only after publishing the default pod-0 primary"
    When call pod0_grace_order
    The status should be success
  End

  Describe "entrypoint functions"
    setup() {
      DATA_DIR=$(mktemp -d)
      HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
      eval "$(entrypoint_function open_ha_startup_gate)"
      eval "$(entrypoint_function local_health_check_schema_present)"
      eval "$(entrypoint_function ha_startup_gate_watch_once)"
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
      COUNT=1 expect_rc 0 local_health_check_schema_present &&
        COUNT=0 expect_rc 1 local_health_check_schema_present &&
        COUNT='' expect_rc 1 local_health_check_schema_present &&
        COUNT=11 expect_rc 1 local_health_check_schema_present &&
        COUNT=1 QUERY_RC=1 expect_rc 1 local_health_check_schema_present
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

    check_watch_once() {
      local_health_check_schema_present() { return "$schema_rc"; }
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

    setup_dcs_probe() {
      eval "$(entrypoint_function syncer_dcs_leader_configmap_absent)"
      SYNCERCTL_BIN="$DATA_DIR/syncerctl"
      cat > "$SYNCERCTL_BIN" <<'EOF'
#!/bin/sh
[ "$1" = dcs-leader-status ] || exit 2
: > "$0.called"
if [ "$STDERR_ONLY" = 1 ]; then exec >&2; fi
echo "${DCS_MESSAGE:-Leader configmap is not found.}"
exit "${DCS_RC:-1}"
EOF
      chmod +x "$SYNCERCTL_BIN"
    }

    check_dcs_probe() {
      setup_dcs_probe
      expect_rc 0 syncer_dcs_leader_configmap_absent &&
        DCS_MESSAGE="Leader configmap exists but leader is empty." expect_rc 1 syncer_dcs_leader_configmap_absent &&
        DCS_RC=0 expect_rc 1 syncer_dcs_leader_configmap_absent &&
        DCS_RC=2 expect_rc 1 syncer_dcs_leader_configmap_absent &&
        DCS_RC=124 expect_rc 1 syncer_dcs_leader_configmap_absent &&
        SYNCERCTL_BIN="$DATA_DIR/missing" expect_rc 1 syncer_dcs_leader_configmap_absent &&
        ( set -e; STDERR_ONLY=1 syncer_dcs_leader_configmap_absent )
    }

    It "requires rc=1 and an explicit missing ConfigMap on stdout or stderr"
      When call check_dcs_probe
      The status should be success
    End

    expect_replica_lock() {
      locked=no
      expect_rc 1 reconcile_sql_listener_for_syncer_secondary_once && [ "$locked" = yes ]
    }

    check_pod0_grace() {
      setup_dcs_probe
      eval "$(entrypoint_function pod0_dcs_bootstrap_grace_active)"
      eval "$(entrypoint_function reconcile_sql_listener_for_syncer_secondary_once)"
      query_local_syncer_role() { echo secondary; }
      local_primary_role_published() { [ "${PUBLISHED:-yes}" = yes ]; }
      date() { echo 100; }
      # Stop at the lock and verify the existing failure path still propagates its rc.
      set_replica_read_only() { locked=yes; return 1; }
      mark_replication_pending() { :; }

      POD_INDEX=0
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=101
      locked=no
      expect_rc 0 reconcile_sql_listener_for_syncer_secondary_once || return 1
      [ "$locked" = no ] && [ -f "$SYNCERCTL_BIN.called" ] || return 1

      rm -f "$SYNCERCTL_BIN.called"
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=100 expect_replica_lock || return 1
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=99 expect_replica_lock || return 1
      POD_INDEX=1 expect_replica_lock || return 1
      PUBLISHED=no expect_replica_lock || return 1
      touch "$DATA_DIR/master.info"
      expect_replica_lock || return 1
      rm -f "$DATA_DIR/master.info"
      [ ! -f "$SYNCERCTL_BIN.called" ] || return 1

      DCS_RC=0 DCS_MESSAGE="Leader is pod-0" expect_replica_lock &&
        DCS_MESSAGE="Leader configmap exists but leader is empty." expect_replica_lock &&
        DCS_RC=2 expect_replica_lock
    }

    It "defers the secondary lock only for a newly published pod-0 with no leader ConfigMap"
      When call check_pod0_grace
      The status should be success
      The output should equal "runtime-secondary-listener-reconcile-defer reason=fresh-pod0-dcs-bootstrap-grace"
      The contents of file "$DATA_DIR/watchdog.log" should include "runtime-secondary-listener-reconcile-defer reason=fresh-pod0-dcs-bootstrap-grace"
    End
  End
End
