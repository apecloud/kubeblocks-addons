# shellcheck shell=bash

Describe "MariaDB replication startup role convergence"
  ENTRYPOINT="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  # Load only the functions and dispatch blocks under test. The full script
  # initializes the data directory and starts mariadbd.
  load_entrypoint() {
    eval "$(awk '
      /^(mark_replication_pending|mark_replication_ready|mark_replication_divergence_pending)\(\) \{/ { fn=1 }
      /^(persist_gtid_divergence_evidence|gtid_state_is_covered_by|fail_closed_for_gtid_divergence)\(\) \{/ { fn=1 }
      /^(local_syncer_primary|divergence_peer_confirmed|local_primary_role_published)\(\) \{/ { fn=1 }
      /^(open_ha_startup_gate|ha_startup_gate_is_closed|reconcile_pod0_ha_startup_gate_without_primary)\(\) \{/ { fn=1 }
      /^(local_syncer_confirmed_secondary_or_gate_closed|wait_primary_can_configure_replication)\(\) \{/ { fn=1 }
      /^(syncer_dcs_leader_configmap_absent|pod0_can_bootstrap_without_dcs_lease|publish_default_pod0_primary)\(\) \{/ { fn=1 }
      /^(retry_default_pod0_primary_bootstrap|pause_syncer_ha_temporarily)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_primary_once|configure_replication_from_primary_service_once|slave_status_is_healthy)\(\) \{/ { fn=1 }
      /^(resume_pending_syncer_ha|hold_divergence_until_promoted_or_exit|reconcile_sql_listener_for_syncer_secondary_once)\(\) \{/ { fn=1 }
      /^(block_existing_datadir_self_election_without_primary|recover_empty_existing_slave_config_once)\(\) \{/ { fn=1 }
      fn { print }
      fn && /^}$/ { fn=0 }
      /^if .*PRIMARY_SID.* = .*SERVICE_ID.*; then$/ { dispatch=1; print "startup_role_dispatch() {" }
      dispatch { print }
      dispatch && /^elif .*SLAVE_STATUS.*; then$/ { existing=1; next }
      existing && /^  if .*POD_INDEX/ { existing=0 }
      existing { entry=entry $0 "\n" }
      dispatch && /^elif .*PRIMARY_SID.*POD_INDEX/ { loop=1; next }
      loop && /^else$/ { loop=0 }
      loop { body=body $0 "\n" }
      dispatch && /^fi$/ {
        print "}\nwait_loop() {\n" body "}\nexisting_slave_entry() {\n" entry "}"
        exit
      }
    ' "$ENTRYPOINT")"
  }

  setup() {
    load_entrypoint
    DATA_DIR=$(mktemp -d)
    trace="$DATA_DIR/events"
    marker="$DATA_DIR/.replication-divergence-pending"
    : > "$trace"
    unset HA_STARTUP_GATE_FILE KB_MARIADB_HA_STARTUP_GATE_FILE
    unset SYNCER_HA_RESUME_PENDING_FILE MARIADB_HEARTBEAT_GTID_DOMAIN
    unset SYNCER_DCS_LEADER_CONFIGMAP_NAME KB_CLUSTER_COMP_NAME CLUSTER_COMPONENT_NAME
    unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE POD_NAMESPACE POD_NAME KB_TTL
    CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=ns CLUSTER_DOMAIN=cluster.local
    SYNCERCTL_BIN=mock-syncerctl
    LOCAL=(local_sql)
    MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=unused MARIADB_PID=42 PRIMARY_HOST=primary
    POD_INDEX=1 SERVICE_ID=2 PRIMARY_SID=1 SLAVE_STATUS=""
    HAS_EXISTING_DATA=true
    clock=100 SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL=145
    SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45 POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
    DIVERGENCE_PEER="" DIVERGENCE_PEER_SINCE=0
    local_role=secondary local_role_rc=0 health_schema=no peer_role=primary peer_role_rc=0 peer_pod=db-mariadb-0
    service_sid=1 sample_sid=1 sample_ro=0 sample_rc=0 local_rc=0 alive=no
    binlog_pos=1-1-11 slave_pos=1-1-11 peer_gtid=1-1-10
    stored="" healthy=yes dcs=empty
    verbose_rc=0 verbose_partial=""
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  record() { echo "$*" >> "$trace"; }
  date() { echo "$clock"; }
  kill() { [ "$*" = "-0 $MARIADB_PID" ] && [ "$alive" = yes ]; }
  wait() { record terminal-wait; }
  prestop_watchdog_log() { record "$@"; }
  lock_remote_root_writes() { record remote-lock "$1"; }
  lock_local_root_writes() { record local-lock "$1"; }
  set_fail_closed_read_only() { record read-only "$1"; }
  set_replica_read_only() { return 0; }
  local_has_user_tables() { return 0; }
  query_primary_service_server_id() { echo "$service_sid"; }
  local_health_check_schema_present() { [ "$health_schema" = yes ]; }
  query_local_syncer_role() { printf '%s' "$local_role"; return "${local_role_rc:-0}"; }
  mariadbd_listen_on_all_interfaces() { [ -f "$DATA_DIR/listening" ]; }
  expose_sql_listener_for_primary_role() {
    record expose "$1"
    touch "$DATA_DIR/listening" "$DATA_DIR/.primary-read-write-ready"
  }
  publish_replica_after_rejoin_ready() {
    record check-replica
    [ "$healthy" = yes ] || return 1
    record published-replica
    mark_replication_ready
  }
  query_slave_status_verbose() {
    if [ "$verbose_rc" -ne 0 ]; then
      printf '%s' "$verbose_partial"
      return "$verbose_rc"
    fi
    [ -n "$stored" ] || return 0
    local running=Yes
    [ "$healthy" = yes ] || running=No
    printf 'Slave_IO_Running: %s\nSlave_SQL_Running: %s\nLast_IO_Errno: 0\nLast_SQL_Errno: 0\n' "$running" "$running"
  }
  local_sql() {
    case "$2" in
      *CONCAT_WS*gtid_binlog_state*gtid_slave_pos*)
        echo "${binlog_pos}${slave_pos:+,$slave_pos}"
        return "$local_rc" ;;
      *gtid_slave_pos*) echo "$slave_pos" ;;
      *gtid_binlog_pos*|*gtid_binlog_state*) echo "$binlog_pos" ;;
      *"SHOW SLAVE STATUS"*) echo "$stored" ;;
      *"CHANGE MASTER"*) record sql-change-master; stored=configured; healthy=yes ;;
      "START SLAVE SQL_THREAD;") record start-sql-thread ;;
      "START SLAVE;") record start-slave ;;
      *"STOP SLAVE"*) record stop-slave ;;
      *) return 1 ;;
    esac
  }
  mariadb() {
    case "$*" in
      *"@@server_id, @@hostname, UPPER(CAST(@@global.read_only AS CHAR)), CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*)
        record sample "$limit"
        printf '%s\t%s\t%s\t%s\n' "$sample_sid" "$peer_pod" "$sample_ro" "$peer_gtid"
        return "$sample_rc" ;;
      *"@@server_id;"*) echo "$service_sid" ;;
      *gtid_binlog*) echo "$peer_gtid" ;;
      *) return 1 ;;
    esac
  }
  timeout() {
    local limit="$1"
    shift
    if [ "$1" = mariadb ]; then shift; mariadb "$@"; return; fi
    [ "$1" = "$SYNCERCTL_BIN" ] || return 1
    shift
    record syncer "$limit" "$@"
    if [ "$1" = pause ]; then return "$pause_rc"; fi
    if [ "$1" = resume ]; then return 0; fi
    if [ "$1" = dcs-leader-status ]; then
      case "$dcs" in
        absent) echo "Leader configmap is not found." >&2; return 1 ;;
        empty) echo "Leader configmap exists but leader is empty."; return 1 ;;
        active) echo "Leader is db-mariadb-1"; return 0 ;;
        timeout) return 124 ;;
      esac
    fi
    printf '%s\r\n' "$peer_role"
    return "${peer_role_rc:-0}"
  }
  tick() { :; }
  sleep() {
    clock=$((clock + $1))
    record sleep "$1"
    [ "$clock" -lt 200 ] || exit 98
    tick "$1"
  }
  # Isolate the entrypoint's terminal exit and bound unsuccessful retries.
  run_startup() { ( "$@" ) > "$DATA_DIR/stdout"; }
  check_rc() {
    local expected="$1" rc=0
    shift
    "$@" >> "$DATA_DIR/stdout" || rc=$?
    [ "$rc" -eq "$expected" ]
  }
  confirm() { check_rc "$1" fail_closed_for_gtid_divergence confirm-peer; }
  covered() { peer_gtid="$binlog_pos"; }
  pod0() {
    POD_INDEX=0 SERVICE_ID=1 PRIMARY_SID="" service_sid="" sample_sid=2 peer_pod=db-mariadb-1
    covered
  }

  It "01 publishes an elected former primary despite a stale Service and no master.info"
    local_role=primary DIVERGENCE_PEER=old
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include "fresh-bootstrap-grace"
  End

  It "02 retains the grace window for a new nonzero replica"
    HAS_EXISTING_DATA=false local_role=primary
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The contents of file "$trace" should include "fresh-bootstrap-grace"
    The path "$DATA_DIR/listening" should not be exist
  End

  It "03 allows promotion at grace expiry"
    HAS_EXISTING_DATA=false local_role=primary clock=145
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The path "$DATA_DIR/listening" should be exist
  End

  It "04 drops previous peer confirmation on primary listener repair"
    touch "$DATA_DIR/.sql-listener-ready"
    DIVERGENCE_PEER=old local_role=primary
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "expose syncer-promoted-primary-existing-listener"
  End

  It "05 never fences a local DCS primary with newer application transactions"
    local_role=primary DIVERGENCE_PEER=old
    binlog_pos=1-1-12 peer_gtid=1-1-11,4294967294-2-545
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "reason=local-dcs-primary"
    The contents of file "$trace" should not include "stop-slave"
  End

  It "06 blocks runtime CHANGE MASTER on concurrent local promotion"
    local_role=primary
    When call check_rc 1 configure_replication_from_primary_service_once
    The status should be success
    The contents of file "$trace" should include "reason=gtid-divergence rc=2"
    The contents of file "$trace" should not include "sql-change-master"
  End

  covered_sequences() {
    gtid_state_is_covered_by "1-1-11,2-2-7" "1-3-12,2-4-7,1-2-10" &&
      gtid_state_is_covered_by "1-1-11,2-2-7" "1-1-9,1-1-11,2-4-7"
  }
  It "07 takes the same server's maximum and falls back to the domain when absent"
    When call covered_sequences
    The status should be success
  End

  invalid_sequences() {
    ! gtid_state_is_covered_by "1-1-+1" "1-1-2" &&
      ! gtid_state_is_covered_by "1-1-1" "1-1-2,1-2-bad" &&
      ! gtid_state_is_covered_by "1-1-1" "1--2" &&
      ! gtid_state_is_covered_by "4294967294-2-bad" "1-1-2" "4294967294" &&
      ! gtid_state_is_covered_by "4294967294-2-550" "4294967294-2-545"
  }
  It "08 rejects invalid sequences and includes the heartbeat domain"
    When call invalid_sequences
    The status should be success
  End

  It "09 samples both binlog state and replicated GTIDs"
    slave_pos=2-2-7 peer_gtid=1-1-11
    When call confirm 2
    The status should be success
    The contents of file "$trace" should include "sample 10"
    The path "$marker" should not be exist
    The path "$DATA_DIR/.replication-pending" should be exist
  End

  It "10 resets confirmation on a failed local query"
    DIVERGENCE_PEER=old local_rc=1
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "reason=no-local-sample"
    The contents of file "$trace" should not include "sample 10"
  End

  It "11 resets confirmation on a timed out peer query even with partial output"
    DIVERGENCE_PEER=old sample_rc=124
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "reason=no-peer-sample"
  End

  It "12 rejects a self-routed sample before coverage"
    DIVERGENCE_PEER=old sample_sid=2
    covered
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "reason=no-peer-sample"
  End

  empty_samples() {
    DIVERGENCE_PEER=old peer_gtid=""
    confirm 1 && [ -z "$DIVERGENCE_PEER" ] || return 1
    DIVERGENCE_PEER=old binlog_pos="" slave_pos="" peer_gtid=1-1-11
    confirm 1
  }
  It "13 resets confirmation when either GTID sample is empty"
    When call empty_samples
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The path "$marker" should not be exist
  End

  It "14 resets confirmation when the sampled peer is a follower"
    DIVERGENCE_PEER=db-mariadb-0 peer_role=secondary
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$trace" should include "syncer 3 --port 3601 --host db-mariadb-0.db-mariadb-headless.ns.svc.cluster.local getrole"
    The contents of file "$trace" should include "reason=peer-not-confirmed"
  End

  change_peer() {
    confirm 2 || return 1
    clock=160 peer_pod=db-mariadb-3
    confirm 2
  }
  It "15 starts a new confirmation interval on a different peer"
    When call change_peer
    The status should be success
    The variable DIVERGENCE_PEER_SINCE should equal 160
    The variable DIVERGENCE_PEER should equal db-mariadb-3
  End

  stable_peer() {
    confirm 2 || return 1
    clock=159
    confirm 2 || return 1
    clock=160
    confirm 0
  }
  It "16 fences true divergence at 60 seconds and records evidence"
    When call stable_peer
    The status should be success
    The contents of file "$trace" should include "stop-slave"
    The contents of file "$trace" should include "read-only gtid-divergence"
    The contents of file "$trace" should include "local-lock gtid-divergence"
    The contents of file "$DATA_DIR/log/replication-divergence.log" should include "decision=divergence-pending"
  End

  It "17 waits for mariadbd only after confirming divergence in the startup loop"
    KB_TTL=2
    When call run_startup wait_loop
    The status should equal 1
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should include "terminal-wait"
    The contents of file "$trace" should not include "sql-change-master"
  End

  It "18 immediately isolates an existing slave with true divergence"
    When call run_startup existing_slave_entry
    The status should equal 1
    The contents of file "$trace" should include "sample 0"
    The contents of file "$trace" should include "terminal-wait"
    The contents of file "$trace" should not include "getrole"
  End

  It "19 permits the existing slave path to recover from unavailable samples"
    sample_rc=124
    When call run_startup existing_slave_entry
    The status should be success
    The path "$marker" should not be exist
  End

  recover_coverage() {
    confirm 2 || return 1
    clock=159
    covered
    confirm 1 && [ -z "$DIVERGENCE_PEER" ] || return 1
    # Another divergence at the old deadline must start a fresh interval.
    clock=160 peer_gtid=1-1-10
    confirm 2 || return 1
    clock=219
    confirm 2
  }
  It "20 restarts the full confirmation window after the primary catches up"
    When call recover_coverage
    The status should be success
    The variable DIVERGENCE_PEER_SINCE should equal 160
    The path "$marker" should not be exist
  End

  It "21 preserves a formal divergence marker when coverage returns"
    DIVERGENCE_PEER=old
    echo "decision=divergence-pending" > "$marker"
    covered
    When call confirm 1
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$marker" should equal "decision=divergence-pending"
  End

  It "22 preserves a concurrent writer's marker during deferral"
    DIVERGENCE_PEER=old peer_role=secondary
    mark_replication_pending() { echo "decision=divergence-pending" > "$marker"; }
    When call confirm 2
    The status should be success
    The variable DIVERGENCE_PEER should equal ""
    The contents of file "$marker" should equal "decision=divergence-pending"
  End

  It "23 accepts an election after the ten-second wait without a terminal fence"
    tick() { if [ "$clock" -ge 113 ]; then local_role=primary; fi; }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "reason=peer-not-confirmed"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include "stop-slave"
    The path "$marker" should not be exist
  End

  It "24 accepts a reacquired lease inside the bounded wait"
    tick() { local_role=primary; }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include "sample 10"
  End

  It "25 resets the confirmation interval when the Service points back to us"
    service_sid=2 DIVERGENCE_PEER=old
    tick() {
      [ -z "$DIVERGENCE_PEER" ] || exit 97
      local_role=primary
    }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
  End

  Describe "pod-0 bootstrap"
    BeforeEach "pod0"

    It "26 waits on an existing empty leader and follows the elected C4 peer"
      tick() { service_sid=2; }
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "read-only wait-primary-loop-entry"
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
      The contents of file "$trace" should not include "expose"
    End

    It "27 does not bootstrap over an active leader during restart"
      dcs=active
      tick() { exit 77; }
      When call run_startup startup_role_dispatch
      The status should equal 77
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should not include "expose"
    End

    bootstrap() { startup_role_dispatch > "$DATA_DIR/stdout"; }
    It "28 supplies ConfigMap and namespace and refreshes both grace deadlines"
      dcs=absent HAS_EXISTING_DATA=false clock=170
      When call bootstrap
      The status should be success
      The contents of file "$trace" should include "syncer 3 dcs-leader-status --configmap db-mariadb-leader -n ns"
      The contents of file "$trace" should include "expose default-pod0-primary"
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should equal 215
      The variable SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL should equal 215
    End

    It "29 allows a restored new cluster with an explicit leader name to bootstrap"
      dcs=absent SYNCER_DCS_LEADER_CONFIGMAP_NAME=custom KB_NAMESPACE=other
      touch "$DATA_DIR/.xtrabackup_restore"
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "dcs-leader-status --configmap custom -n other"
      The contents of file "$trace" should include "expose default-pod0-primary"
    End

    It "30 refuses an empty replacement volume in an existing cluster"
      HAS_EXISTING_DATA=false
      tick() { exit 77; }
      When call run_startup startup_role_dispatch
      The status should equal 77
      The contents of file "$trace" should not include "expose"
    End

    It "31 retries a cold start after API timeout"
      HAS_EXISTING_DATA=false dcs=timeout
      tick() { dcs=absent; }
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include "expose default-pod0-primary"
    End

    It "32 bootstraps after syncer deletes a previous generation's active leader"
      HAS_EXISTING_DATA=false dcs=active
      tick() { dcs=absent; }
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include "expose default-pod0-primary"
    End

    blocked_bootstrap() {
      dcs=absent
      touch "$DATA_DIR/master.info"
      ! pod0_can_bootstrap_without_dcs_lease || return 1
      rm "$DATA_DIR/master.info"
      touch "$DATA_DIR/.prestop-fence-started"
      ! pod0_can_bootstrap_without_dcs_lease
    }
    It "33 checks master.info and preStop before probing DCS"
      When call blocked_bootstrap
      The status should be success
      The contents of file "$trace" should not include "dcs-leader-status"
    End

    It "34 waits for syncer to initialize a former primary's empty slave_pos"
      PRIMARY_SID=2 service_sid=2 slave_pos=""
      tick() { if [ "$1" = 3 ]; then slave_pos=$binlog_pos; fi; }
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
      The contents of file "$trace" should include "published-replica"
    End

    It "35 refreshes expired grace after a partially initialized bootstrap retries"
      dcs=timeout clock=150 KB_CLUSTER_COMP_NAME=previous-leader
      tick() { dcs=absent; }
      When call bootstrap
      The status should be success
      The contents of file "$trace" should include "--configmap previous-leader -n ns"
      The variable SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL should equal 198
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should equal 198
    End

    It "36 restores under the same name after removal of an old empty leader"
      touch "$DATA_DIR/.xtrabackup_restore"
      tick() { dcs=absent; }
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include "expose default-pod0-primary"
    End
  End

  Describe "rejoin with matching peer GTIDs"
    BeforeEach "covered"

    It "37 waits for the missing local write domain before CHANGE MASTER"
      binlog_pos=1-1-11,2-2-7 peer_gtid=1-1-11,2-2-7
      tick() { if [ "$1" = 3 ]; then slave_pos=$binlog_pos; fi; }
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
      The contents of file "$trace" should include "sql-change-master"
    End

    It "38 waits for SetGTIDPurgedIfNeed to remove the restore marker"
      touch "$DATA_DIR/.xtrabackup_restore"
      tick() { if [ "$1" = 3 ]; then rm "$DATA_DIR/.xtrabackup_restore"; fi; }
      When call run_startup wait_loop
      The status should be success
      The path "$DATA_DIR/.xtrabackup_restore" should not be exist
      The contents of file "$trace" should include "sql-change-master"
    End

    It "39 reuses Follow's stored configuration without waiting ten seconds"
      stored=configured
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should not include "sleep 1"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should include "reason=slave-already-configured"
      The contents of file "$trace" should include "published-replica"
    End

    It "40 retries CHANGE MASTER for a persistently unhealthy stored slave"
      stored=configured healthy=no
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "sleep 5"
      The contents of file "$trace" should not include "reason=no-local-slave-status-verbose"
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "41 keeps a connection repaired by Follow during retry backoff"
      stored=configured healthy=no
      tick() { if [ "$1" = 5 ]; then healthy=yes; fi; }
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "sleep 5"
      The contents of file "$trace" should not include "sleep 1"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "42 skips CHANGE MASTER if elected just as the equal GTID check completes"
      query_local_syncer_role() {
        if grep -q "^sample 10" "$trace"; then echo primary; else echo secondary; fi
      }
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "startup-wait-primary-dcs-primary action=skip-change-master"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should include "expose syncer-promoted-primary"
    End

    It "43 avoids locking a primary promoted before wait-loop entry"
      local_role=primary
      When call run_startup startup_role_dispatch
      The status should be success
      The contents of file "$trace" should not include "wait-primary-loop-entry"
      The contents of file "$trace" should include "expose syncer-promoted-primary"
    End

    # A command substitution runs in a subshell. Use a file to fail the
    # selected statement once, even across multiple polling iterations.
    fail_sql_once() {
      if [ ! -f "$DATA_DIR/failed" ] && [[ "$2" == *"$fail_statement"* ]] &&
          { [ -z "$after_event" ] || grep -q "^$after_event" "$trace"; }; then
        touch "$DATA_DIR/failed"
        record sql-failed "retry=$_reconfigure_stored_slave"
        echo "$partial_output"
        return 1
      fi
      local_sql "$@"
    }
    inject_failure() {
      LOCAL=(fail_sql_once)
      fail_statement="$1" after_event="${2:-}" partial_output="${3:-}"
    }

    retry_position_read() {
      binlog_pos=1-1-11,2-2-7 peer_gtid=1-1-11,2-2-7
      inject_failure "SELECT @@global.$1;"
      retries=0
      tick() {
        [ "$1" = 3 ] || return 0
        grep -q '^sql-change-master' "$trace" && exit 94
        if [ -n "$stored" ] && [ "$_reconfigure_stored_slave" != true ]; then exit 95; fi
        retries=$((retries + 1))
        # First the query recovers, then Follow merges the missing domain.
        if [ "$retries" = 2 ]; then slave_pos="$binlog_pos"; fi
      }
      run_startup wait_loop
    }

    It "44 defers on binlog_pos read failure and waits for all domains before configuring"
      When call retry_position_read gtid_binlog_pos
      The status should be success
      The contents of file "$trace" should include "reason=no-local-gtid-binlog-pos"
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "45 preserves a pending reconfiguration across slave_pos failure and cursor alignment"
      stored=configured healthy=no
      When call retry_position_read gtid_slave_pos
      The status should be success
      The contents of file "$trace" should include "reason=no-local-gtid-slave-pos"
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "46 reuses Follow's connection after a failed Step 2 status query"
      stored=configured
      inject_failure "SHOW SLAVE STATUS;" "sample 10"
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "reason=no-local-slave-status"
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should not include "stop-slave"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should include "reason=slave-already-configured"
      The contents of file "$trace" should include "published-replica"
    End

    It "47 ignores partial status output from a failed election poll"
      stored=configured
      inject_failure "SHOW SLAVE STATUS;" "" partial
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "sleep 1"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "48 keeps the retry flag until the replacement connection starts"
      stored=configured healthy=no
      inject_failure "CHANGE MASTER TO"
      tick() {
        if [ "$1" = 5 ] && [ -f "$DATA_DIR/failed" ]; then
          [ "$_reconfigure_stored_slave" = true ] || exit 96
          record retry-after-failure
        fi
      }
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "sql-failed retry=true"
      The contents of file "$trace" should include "retry-after-failure"
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "49 discards partial status after CHANGE MASTER and retries before publishing"
      inject_failure "SHOW SLAVE STATUS;" "sql-change-master" partial
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "reason=no-local-slave-status-after-change-master"
      The contents of file "$DATA_DIR/stdout" should not include "did not store config"
      The contents of file "$trace" should include "sleep 5"
      The contents of file "$trace" should include "reason=slave-already-configured"
      The contents of file "$trace" should include "published-replica"
    End
  End

  It "50 waits for both cursor alignment and restore completion with an open HA gate"
    KB_MARIADB_HA_STARTUP_GATE_FILE="$DATA_DIR/ha-ready"
    touch "$KB_MARIADB_HA_STARTUP_GATE_FILE" "$DATA_DIR/.xtrabackup_restore"
    binlog_pos=1-1-11,2-2-7
    covered
    tick() {
      [ "$1" = 3 ] || return 0
      if [ -f "$DATA_DIR/.xtrabackup_restore" ]; then
        rm "$DATA_DIR/.xtrabackup_restore"
      else
        slave_pos="$binlog_pos"
        record cursor-aligned
      fi
    }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
    The contents of file "$trace" should include "cursor-aligned"
    The contents of file "$trace" should include "sql-change-master"
  End

  It "51 starts replication while syncer is waiting for the HA gate to open"
    KB_MARIADB_HA_STARTUP_GATE_FILE="$DATA_DIR/ha-ready"
    binlog_pos=1-1-11,2-2-7
    covered
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should not include "reason=await-syncer-gtid-slave-pos"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "published-replica"
  End

  It "52 rechecks the peer after a failed replica publication during failover"
    stored=configured healthy=no
    covered
    publish_replica_after_rejoin_ready() {
      if [ "$healthy" = no ]; then
        peer_gtid=1-1-10 peer_role=secondary
        return 1
      fi
      record published-replica
    }
    tick() {
      case "$1" in
        5) [ "$_reconfigure_stored_slave" = true ] || exit 96 ;;
        3) covered; peer_role=primary healthy=yes ;;
      esac
    }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "sleep 5"
    The contents of file "$trace" should include "reason=peer-not-confirmed"
    The contents of file "$trace" should not include "sample 0"
    The contents of file "$trace" should not include "stop-slave"
    The contents of file "$trace" should not include "sql-change-master"
    The contents of file "$trace" should not include "terminal-wait"
    The contents of file "$trace" should include "published-replica"
  End

  heartbeat_rejoin() {
    binlog_pos=1-1-11,4294967294-2-550
    slave_pos=1-1-11,4294967294-2-545
    peer_gtid="$slave_pos"
    DIVERGENCE_PEER=old
    check_rc 1 fail_closed_for_gtid_divergence && [ -z "$DIVERGENCE_PEER" ] || return 1
    DIVERGENCE_PEER=old
    confirm 1 && [ -z "$DIVERGENCE_PEER" ] || return 1
    tick() { if [ "$1" = 3 ]; then slave_pos="$binlog_pos"; fi; }
    run_startup wait_loop
  }
  It "53 ignores heartbeat lag for divergence but requires a complete local cursor"
    When call heartbeat_rejoin
    The status should be success
    The contents of file "$trace" should include "reason=await-syncer-gtid-slave-pos"
    The contents of file "$trace" should not include "stop-slave"
    The contents of file "$trace" should include "sql-change-master"
  End

  orphan_transaction() {
    ! gtid_state_is_covered_by "1-1-11" "1-1-10,1-2-15" || return 1
    ! gtid_state_is_covered_by "1-1-11,2-2-7" "1-1-9,1-3-12,2-2-7" || return 1
    peer_gtid=1-1-10,1-2-15
    stable_peer
  }
  It "54 fences an orphan transaction after 60 seconds despite another server advancing"
    When call orphan_transaction
    The status should be success
    The path "$marker" should be exist
    The contents of file "$trace" should include "stop-slave"
    The contents of file "$trace" should include "read-only gtid-divergence"
  End

  It "55 keeps Follow's repaired connection when verbose status times out with partial output"
    stored=configured healthy=no
    covered
    tick() {
      case "$1" in
        5)
          healthy=yes
          # Both the early poll and Step 2 see healthy fields on a failed query.
          verbose_partial="$(query_slave_status_verbose)"
          verbose_rc=124 ;;
        3)
          [ "$_reconfigure_stored_slave" = true ] || exit 96
          verbose_rc=0 ;;
      esac
    }
    When call run_startup wait_loop
    The status should be success
    The contents of file "$trace" should include "reason=no-local-slave-status-verbose"
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should not include "stop-slave"
    The contents of file "$trace" should not include "sql-change-master"
    The contents of file "$trace" should include "reason=slave-already-configured"
    The contents of file "$trace" should include "published-replica"
  End

  verbose_query_exit_codes() {
    eval "$(awk '/^query_slave_status_verbose\(\) \{/ { fn=1 } fn { print } fn && /^}$/ { exit }' "$ENTRYPOINT")"
    local SOCK="$DATA_DIR/mysql.sock" mariadb_rc
    mariadb() {
      [ "$limit" = 5 ] && [ "$4" = "$SOCK" ] && [ "$6" = 'SHOW SLAVE STATUS\G' ] || return 99
      return "$mariadb_rc"
    }
    for mariadb_rc in 124 1 0; do
      check_rc "$mariadb_rc" query_slave_status_verbose || return 1
    done
    [ ! -s "$DATA_DIR/stdout" ]
  }
  It "56 propagates timeout, SQL error and successful empty results from the real verbose query"
    When call verbose_query_exit_codes
    The status should be success
  End

  configure_gate() {
    KB_MARIADB_HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
    HA_STARTUP_GATE_FILE="$KB_MARIADB_HA_STARTUP_GATE_FILE"
  }
  start_pod0_without_heartbeat() {
    pod0
    configure_gate
    mark_replication_pending
    tick() {
      # InitializeDCS and Promote cannot run until syncer passes the gate.
      [ -f "$KB_MARIADB_HA_STARTUP_GATE_FILE" ] || return 0
      ! local_primary_role_published && [ ! -f "$DATA_DIR/.replication-ready" ] &&
        [ ! -f "$DATA_DIR/listening" ] && [ -f "$DATA_DIR/.replication-pending" ] || exit 97
      record gate-observed "$clock"
      case "$dcs" in
        active) dcs=absent ;;
        empty) local_role=primary ;;
      esac
    }
    run_startup startup_role_dispatch
  }

  It "57 lets syncer clear the previous generation's ConfigMap before pod-0 bootstraps"
    HAS_EXISTING_DATA=false dcs=active peer_role=secondary
    When call start_pod0_without_heartbeat
    The status should be success
    The contents of file "$trace" should include "read-only wait-primary-loop-entry"
    The contents of file "$trace" should include "gate-observed 103"
    The contents of file "$trace" should include "ha-startup-gate-open reason=pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "expose default-pod0-primary"
    The contents of file "$trace" should not include "expose syncer-promoted-primary"
  End

  check_first_promotion() {
    configure_gate
    PRIMARY_SID="" service_sid="" HAS_EXISTING_DATA=false
    tick() { exit 77; }
    check_rc 77 run_startup startup_role_dispatch && [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1

    pod0
    PRIMARY_SID=2 service_sid=2 slave_pos=""
    tick() { :; }
    run_startup startup_role_dispatch && [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1

    # Restart pod-0 before the first Promote created the heartbeat table.
    rm -f "$DATA_DIR/.sql-listener-ready"
    HAS_EXISTING_DATA=true dcs=empty
    start_pod0_without_heartbeat
  }
  It "58 keeps replicas gated but allows the first promotion with an existing empty leader"
    When call check_first_promotion
    The status should be success
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "ha-startup-gate-open reason=pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include "expose default-pod0-primary"
  End

  promotion_in_progress() {
    local_role_rc=255
    local_role='getrole failed: {"errorCode":"ERR_OPERATION_FAILED","message":"operation exec failed: mariadb primary promotion in progress"}'
  }
  load_role_query() {
    eval "$(awk '/^query_local_syncer_role\(\) \{/ { fn=1 } fn { print } fn && /^}$/ { exit }' "$ENTRYPOINT")"
    unset -f timeout
    export local_role local_role_rc
    SYNCERCTL_BIN="$DATA_DIR/syncerctl"
    cat > "$SYNCERCTL_BIN" <<'EOF'
#!/bin/sh
[ "$*" = "--host 127.0.0.1 --port 3601 getrole" ] || exit 99
printf '%s\r\n' "$local_role"
exit "$local_role_rc"
EOF
    chmod +x "$SYNCERCTL_BIN"
  }
  check_role_exit_codes() {
    load_role_query
    local out rc=0
    out=$(query_local_syncer_role) && [ "$out" = secondary ] || return 1
    local_role=primary
    local_syncer_primary || return 1
    promotion_in_progress
    out=$(query_local_syncer_role) || rc=$?
    [ "$rc" = 255 ] && [ "$out" = "$local_role" ] && ! local_syncer_primary || return 1
    local_role=primary local_role_rc=124
    check_rc 124 query_local_syncer_role && ! local_syncer_primary
  }
  It "59 strips CRLF and preserves getrole errors, including timeouts with partial output"
    When call check_role_exit_codes
    The status should be success
  End

  check_promotion_rejoin() {
    promotion_in_progress
    DIVERGENCE_PEER=old
    check_rc 2 fail_closed_for_gtid_divergence && [ -z "$DIVERGENCE_PEER" ] || return 1
    covered
    check_rc 1 configure_replication_from_primary_service_once || return 1
    configure_gate
    touch "$HA_STARTUP_GATE_FILE"
    tick() { if [ "$1" = 3 ]; then local_role=primary local_role_rc=0; fi; }
    run_startup wait_loop || return 1
    if grep -Eq 'sql-change-master|stop-slave|wait-primary-loop-entry' "$trace"; then return 1; fi

    # A fresh replica must replay the heartbeat DDL before syncer can start.
    (
      DATA_DIR="$DATA_DIR/cold"
      mkdir "$DATA_DIR"
      configure_gate
      HAS_EXISTING_DATA=false slave_pos=""
      wait_loop
    ) >> "$DATA_DIR/stdout"
  }
  It "60 defers runtime and startup reconfiguration during promotion except behind a closed gate"
    When call check_promotion_rejoin
    The status should be success
    The contents of file "$trace" should include "reason=local-syncer-not-secondary"
    The contents of file "$trace" should include "wait-primary-rejoin-defer reason=local-syncer-role-uncertain rc=255"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "start-sql-thread"
    The contents of file "$trace" should include "published-replica"
  End

  probe_transition() {
    local DATA_DIR="$DATA_DIR/$1" trigger=yes
    local trace="$DATA_DIR/events"
    mkdir "$DATA_DIR"
    local_role=secondary local_role_rc=0 stored=configured
    lock_remote_root_writes() {
      record remote-lock "$1"
      if [ "$trigger" = yes ]; then
        trigger=no
        promotion_in_progress
      fi
    }
    check_rc 1 reconcile_sql_listener_for_syncer_secondary_once || return 1
    grep -q 'replica-lock-abort-on-syncer-role-uncertain label=runtime-secondary-reconcile-after-remote-lock rc=255' "$trace" || return 1
    reconcile_sql_listener_for_syncer_secondary_once || return 1
    reconcile_sql_listener_for_syncer_primary_once || return 1
    if grep -Eq '^(read-only|local-lock|semisync|start-slave|expose)' "$trace"; then return 1; fi
    [ ! -f "$DATA_DIR/.replication-ready" ] || return 1

    local_role="$1" local_role_rc=0
    reconcile_sql_listener_for_syncer_secondary_once || return 1
    reconcile_sql_listener_for_syncer_primary_once
  }
  check_promotion_transitions() {
    load_role_query
    eval "$(awk '
      /^(replica_lock_abort_if_syncer_primary|set_replica_read_only|accept_syncer_primary_promotion_from_replica_path)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_secondary_once|pod0_dcs_bootstrap_grace_active)\(\) \{/ { fn=1 }
      /^(keep_replica_pending_until_healthy|wait_for_replication_healthy|publish_replica_after_rejoin_ready)\(\) \{/ { fn=1 }
      fn { print }
      fn && /^}$/ { fn=0 }
    ' "$ENTRYPOINT")"
    ensure_semisync_replica_role() { record semisync "$1"; }
    expose_sql_listener_for_safe_role() { record safe-listener "$1"; }
    recover_semisync_slave_health_after_rejoin() { :; }
    probe_transition primary && probe_transition secondary
  }
  It "61 interrupts replica fencing during promotion and resumes the confirmed role on the next probe"
    When call check_promotion_transitions
    The status should be success
    The contents of file "$DATA_DIR/primary/events" should include "expose syncer-promoted-primary"
    The contents of file "$DATA_DIR/primary/events" should not include "read-only runtime-secondary-reconcile"
    The contents of file "$DATA_DIR/secondary/events" should include "read-only runtime-secondary-reconcile"
    The contents of file "$DATA_DIR/secondary/events" should include "local-lock runtime-secondary-reconcile"
    The file "$DATA_DIR/secondary/.replication-ready" should be exist
  End

  rebuild_during_service_gap() {
    pod0
    configure_gate
    PRIMARY_SID="$1" HAS_EXISTING_DATA=false slave_pos="" dcs=active peer_role=primary
    tick() {
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || exit 97
      if [ "$1" = 3 ]; then
        [ "${_peer_primary_seen:-false}" = true ] || exit 96
        service_sid=2
      fi
    }
    run_startup startup_role_dispatch
  }
  It "62 keeps a rebuilt pod-0 gated when the Service disappears after the initial primary probe"
    When call rebuild_during_service_gap 2
    The status should be success
    The contents of file "$trace" should not include "getrole"
    The contents of file "$trace" should not include "pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "published-replica"
    The file "$HA_STARTUP_GATE_FILE" should not be exist
  End

  It "63 checks the live DCS leader when the Service is unavailable from startup"
    When call rebuild_during_service_gap ""
    The status should be success
    The contents of file "$trace" should include "syncer 3 --port 3601 --host db-mariadb-1.db-mariadb-headless.ns.svc.cluster.local getrole"
    The contents of file "$trace" should not include "pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "published-replica"
    The file "$HA_STARTUP_GATE_FILE" should not be exist
  End

  It "64 remembers a primary first seen inside the loop across a replica publication retry"
    pod0
    configure_gate
    HAS_EXISTING_DATA=false service_sid=2 stored=configured healthy=no
    tick() {
      case "$1" in
        5) service_sid="" ;;
        3) service_sid=2 healthy=yes ;;
      esac
    }
    When call run_startup startup_role_dispatch
    The status should be success
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should not include "pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "published-replica"
    The file "$HA_STARTUP_GATE_FILE" should not be exist
  End

  It "65 retries an unreachable old leader once before allowing stale ConfigMap cleanup"
    HAS_EXISTING_DATA=false dcs=active peer_role="" peer_role_rc=124
    When call start_pod0_without_heartbeat
    The status should be success
    The contents of file "$trace" should include "gate-observed 106"
    The contents of file "$trace" should include "expose default-pod0-primary"
  End

  check_rejected_sample() {
    DIVERGENCE_PEER=old
    check_rc 2 fail_closed_for_gtid_divergence && [ -z "$DIVERGENCE_PEER" ] || return 1
    confirm 2 || return 1
    check_rc 1 configure_replication_from_primary_service_once
  }
  Context "peer validity"
    Parameters
      1 ON
      1 1
      2 OFF
    End
    It "defers fencing and reconfiguration for server $1 with read_only=$2"
      sample_sid="$1" sample_ro="$2"
      When call check_rejected_sample
      The status should be success
      The contents of file "$trace" should include "reason=gtid-divergence rc=2"
      The contents of file "$trace" should not include "stop-slave"
      The contents of file "$trace" should not include "sql-change-master"
      The path "$marker" should not be exist
    End
  End

  check_sample_boundaries() {
    sample_rc=124
    check_rc 1 fail_closed_for_gtid_divergence && confirm 2 || return 1
    sample_rc=0 sample_sid=""
    check_rc 1 fail_closed_for_gtid_divergence && confirm 2 || return 1
    sample_sid=1 sample_ro=OFF MARIADB_HEARTBEAT_GTID_DOMAIN=44
    binlog_pos=44-2-99 slave_pos=1-1-10
    check_rc 1 fail_closed_for_gtid_divergence &&
      ! gtid_state_is_covered_by "$binlog_pos" "$slave_pos"
  }
  It "distinguishes missing samples from read-only peers and skips a custom heartbeat only across nodes"
    When call check_sample_boundaries
    The status should be success
    The path "$marker" should not be exist
  End

  quarantine_startup() {
    local site="$1"
    SLAVE_STATUS=configured alive=yes KB_TTL=1 MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
    case "$site" in
      1) pod0; PRIMARY_SID=2; MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=10 ;;
      2|2b) pod0; sample_rc=124 ;;
      3|3b) sample_rc=124 ;;
      4) SLAVE_STATUS="" ;;
    esac
    peer_gtid=1-1-10
    publish_replica_after_rejoin_ready() {
      [ ! -f "$marker" ] || exit 91
      case "$site" in 2|3) sample_rc=0 ;; esac
      return 1
    }
    # In 2b/3b, the peer becomes reachable only during empty-config recovery.
    query_slave_status_verbose() { return 0; }
    query_primary_service_server_id() { echo "$sample_sid"; }
    if [[ "$site" = *b ]]; then
      set_replica_read_only() { sample_rc=0; }
    fi
    tick() {
      if [ -f "$marker" ]; then
        [ "$1" = 1 ] && [ -f "$DATA_DIR/.replication-pending" ] || exit 92
        local_role=primary
      fi
    }
    startup_role_dispatch
    [ "$site" != 1 ] || [ -z "$PRIMARY_SID" ] || return 1
    local_primary_role_published
  }
  Context "quarantined startup paths"
    Parameters
      1 existing-slave-startup
      2 existing-slave-blocked-self-election
      2b existing-slave-blocked-self-election-recover
      3 existing-slave-rejoin
      3b existing-slave-rejoin-recover
      4 wait-primary-confirm-peer
    End
    It "keeps primary reconciliation live in quarantine at $2"
      When call run_startup quarantine_startup "$1"
      The status should be success
      The contents of file "$trace" should include "divergence-quarantine-enter label=$2"
      The contents of file "$trace" should include "divergence-quarantine-exit label=$2 reason=syncer-promoted-primary"
      The contents of file "$trace" should not include "stale-slave-no-primary"
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should not include "start-slave"
      The contents of file "$trace" should not include "sleep 5"
      The contents of file "$trace" should not include "terminal-wait"
      The file "$DATA_DIR/.replication-ready" should be exist
      The path "$marker" should not be exist
    End
  End

  It "waits for shutdown without publishing if preStop starts in quarantine"
    alive=yes local_role=primary
    touch "$marker" "$DATA_DIR/.prestop-fence-started"
    When call run_startup hold_divergence_until_promoted_or_exit shutdown
    The status should equal 1
    The contents of file "$trace" should include "terminal-wait"
    The contents of file "$trace" should not include "expose"
    The file "$marker" should be exist
  End

  It "skips the entire runtime secondary tick while divergence is pending"
    touch "$marker"
    query_local_syncer_role() { record unexpected-role-probe; echo secondary; }
    When call reconcile_sql_listener_for_syncer_secondary_once
    The status should be success
    The contents of file "$trace" should be blank
    The file "$marker" should be exist
  End

  failed_startup_expose() {
    pod0
    HAS_EXISTING_DATA=false MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
    case "$1" in
      primary-service-route) PRIMARY_SID=1 ;;
      stale-slave-no-primary) SLAVE_STATUS=configured ;;
    esac
    expose_sql_listener_for_primary_role() { record expose "$1"; return 1; }
    startup_role_dispatch
    record runtime
  }
  Context "failed primary publication"
    Parameters
      primary-service-route
      stale-slave-no-primary
    End
    It "falls through to runtime reconciliation after $1 exposure fails"
      When call run_startup failed_startup_expose "$1"
      The status should be success
      The contents of file "$trace" should include "expose $1"
      The contents of file "$trace" should include runtime
      The contents of file "$trace" should not include terminal-wait
      The file "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End

  bootstrap_after_pause_timeout() {
    local event="$1" pause_rc=124
    pod0
    configure_gate
    alive=yes dcs=absent
    # Exercise the real pause, recovery record and listener publication.
    eval "$(awk '/^expose_sql_listener_for_primary_role\(\) \{/ { fn=1 } fn { print } fn && /^}$/ { exit }' "$ENTRYPOINT")"
    stop_mariadbd_process() { record stop; }
    start_mariadbd_process() { touch "$DATA_DIR/listening"; }
    wait_for_mariadb_local() { return 0; }
    reset_semisync_master_ack_receiver_if_enabled() { :; }
    ensure_semisync_primary_role() { return 0; }
    set_primary_read_write() { record writable "$@"; touch "$DATA_DIR/.primary-read-write-ready"; }
    tick() {
      [ "$1" = 3 ] || exit 90
      [ -f "$DATA_DIR/.syncer-ha-resume-pending" ] && [ -f "$DATA_DIR/.replication-pending" ] &&
        [ ! -f "$DATA_DIR/listening" ] && [ ! -f "$DATA_DIR/.replication-ready" ] || exit 91
      pause_rc=0
      record retry "$event"
      case "$event" in
        peer) service_sid=2 ;;
        master-info) touch "$DATA_DIR/master.info" ;;
        prestop) touch "$DATA_DIR/.prestop-fence-started" ;;
        promoted) local_role=primary ;;
      esac
    }
    startup_role_dispatch
  }
  Context "retrying the first lease after a pause timeout"
    Parameters
      false
      true
    End
    It "resumes HA and checks DCS again before publishing pod-0 with HAS_EXISTING_DATA=$1"
      HAS_EXISTING_DATA="$1"
      When call run_startup bootstrap_after_pause_timeout bootstrap
      The status should be success
      The contents of file "$trace" should include "syncerctl-temporary-pause label=primary-listener-default-pod0-primary rc=124"
      The contents of file "$trace" should include "retry bootstrap
syncer 3 resume
syncerctl-resume label=runtime-reconcile attempt=1 rc=0
syncer 3 dcs-leader-status"
      The contents of file "$trace" should include "writable default-pod0-primary no-dcs-check"
      The file "$DATA_DIR/.replication-ready" should be exist
      The path "$DATA_DIR/.replication-pending" should not be exist
      The path "$DATA_DIR/.syncer-ha-resume-pending" should not be exist
    End
  End

  Context "giving up first-lease bootstrap"
    Parameters
      peer
      master-info
      prestop
    End
    It "leaves publication pending when $1 appears during backoff"
      When call run_startup bootstrap_after_pause_timeout "$1"
      The status should be success
      The contents of file "$trace" should include "retry $1"
      The contents of file "$trace" should not include "syncer 3 resume"
      The contents of file "$trace" should not include "primary-listener-default-pod0-primary rc=0"
      The path "$DATA_DIR/listening" should not be exist
      The file "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End

  It "accepts a syncer promotion before attempting another default publication"
    When call run_startup bootstrap_after_pause_timeout promoted
    The status should be success
    The contents of file "$trace" should include "writable syncer-promoted-primary require-dcs-lease-rebind"
    The contents of file "$trace" should not include "writable default-pod0-primary"
    The file "$DATA_DIR/.replication-ready" should be exist
  End
End
