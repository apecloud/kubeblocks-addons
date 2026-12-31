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
      /^wait_for_xtrabackup_restore_complete$/ { restore = NR }
      index($0, "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then") == 1 { branch = NR; exit }
      END { exit !(lock && lock < sid && sid < status && status < watch && watch < restore && restore < branch) }
    ' "$ENTRYPOINT"
  }

  It "starts the watcher after both probes and waits for restore before role selection"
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

  Describe "entrypoint functions"
    setup() {
      DATA_MOUNT=$(mktemp -d)
      DATA_DIR="$DATA_MOUNT/data"
      mkdir "$DATA_DIR"
      eval "$(entrypoint_function wait_for_xtrabackup_restore_complete)"
      HA_STARTUP_GATE_FILE="$DATA_MOUNT/.syncer-ha-ready"
      eval "$(entrypoint_function open_ha_startup_gate)"
      eval "$(entrypoint_function local_health_check_schema_present)"
      eval "$(entrypoint_function ha_startup_gate_watch_once)"
      eval "$(entrypoint_function start_ha_startup_gate_watcher)"
    }
    cleanup() { rm -rf "${DATA_MOUNT:?}"; }
    BeforeEach "setup"
    AfterEach "cleanup"

    prestop_watchdog_log() { echo "$*" >> "$DATA_MOUNT/watchdog.log"; }
    expect_rc() {
      local expected="$1" rc=0
      shift
      "$@" || rc=$?
      [ "$rc" -eq "$expected" ]
    }

    It "leaves the gate untouched without a restore marker"
      When call wait_for_xtrabackup_restore_complete
      The status should be success
      The path "$HA_STARTUP_GATE_FILE" should not be exist
    End

    It "opens the gate without a heartbeat table and waits for syncer to clear the marker"
      touch "$DATA_DIR/.xtrabackup_restore"
      MARIADB_PID=$$
      sleep() {
        [ -f "$HA_STARTUP_GATE_FILE" ] && [ -f "$DATA_DIR/.xtrabackup_restore" ] || exit 1
        rm "$DATA_DIR/.xtrabackup_restore"
      }
      When run wait_for_xtrabackup_restore_complete
      The status should be success
      The output should equal "ha-startup-gate-open reason=xtrabackup-restore-pending"
      The path "$DATA_DIR/.xtrabackup_restore" should not be exist
    End

    check_restore_exit() {
      touch "$DATA_DIR/.xtrabackup_restore"
      (exit 23) &
      MARIADB_PID=$!
      kill() { [ "$1" = -0 ] && [ "$2" = "$MARIADB_PID" ] && [ -f "$DATA_MOUNT/.prestop-fence-started" ]; }
      sleep() { exit 1; }
      wait_for_xtrabackup_restore_complete
      exit 1
    }

    It "exits with mariadbd status on preStop without opening the gate or clearing the marker"
      touch "$DATA_MOUNT/.prestop-fence-started"
      When run check_restore_exit
      The status should equal 23
      The path "$HA_STARTUP_GATE_FILE" should not be exist
      The path "$DATA_DIR/.xtrabackup_restore" should be exist
    End

    It "exits with the dead mariadbd status without opening the gate or clearing the marker"
      When run check_restore_exit
      The status should equal 23
      The path "$HA_STARTUP_GATE_FILE" should not be exist
      The path "$DATA_DIR/.xtrabackup_restore" should be exist
    End

    check_schema_query() {
      INTERNAL_LOCAL=("$DATA_MOUNT/mariadb")
      cat > "$DATA_MOUNT/mariadb" <<'EOF'
#!/bin/sh
[ "$1" = "-e" ] || exit 2
[ "$2" = "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='kubeblocks' AND TABLE_NAME='kb_health_check';" ] || exit 2
printf ' \t%s\r\n' "$COUNT"
exit "${QUERY_RC:-0}"
EOF
      chmod +x "$DATA_MOUNT/mariadb"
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
      The contents of file "$DATA_MOUNT/watchdog.log" should equal "ha-startup-gate-open reason=primary-path-test"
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

    check_fenced_gate() {
      touch "$DATA_MOUNT/.prestop-fence-started"
      local_health_check_schema_present() { return 0; }
      expect_rc 1 open_ha_startup_gate primary-path-test || return 1
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1
      expect_rc 1 ha_startup_gate_watch_once
    }

    It "refuses both primary and schema-based gate opens during preStop"
      When call check_fenced_gate
      The status should be success
      The output should be blank
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The contents of file "$DATA_MOUNT/watchdog.log" should include "skip-ha-startup-gate-open label=primary-path-test reason=prestop-fence-started"
      The contents of file "$DATA_MOUNT/watchdog.log" should include "skip-ha-startup-gate-open label=local-health-check-schema-present reason=prestop-fence-started"
    End

    run_watcher() {
      start_ha_startup_gate_watcher
      wait "$!"
    }

    It "exits without querying the heartbeat table when preStop already started"
      touch "$DATA_MOUNT/.prestop-fence-started"
      local_health_check_schema_present() { touch "$DATA_MOUNT/queried"; }
      When call run_watcher
      The status should be success
      The output should be blank
      The file "$DATA_MOUNT/queried" should not be exist
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The file "$DATA_MOUNT/watchdog.log" should not be exist
    End

    It "exits without opening the gate when preStop starts during the heartbeat table query"
      local_health_check_schema_present() { touch "$DATA_MOUNT/.prestop-fence-started"; return 0; }
      When call run_watcher
      The status should be success
      The output should be blank
      The file "$HA_STARTUP_GATE_FILE" should not be exist
      The contents of file "$DATA_MOUNT/watchdog.log" should equal "skip-ha-startup-gate-open label=local-health-check-schema-present reason=prestop-fence-started"
    End
  End
End
