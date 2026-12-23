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
      /^(syncer_dcs_leader_configmap_absent|pod0_can_bootstrap_without_dcs_lease|publish_default_pod0_primary)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_primary_once|configure_replication_from_primary_service_once|slave_status_is_healthy)\(\) \{/ { fn=1 }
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
    unset SYNCER_HA_READY_FILE SYNCER_DCS_LEADER_CONFIGMAP_NAME KB_CLUSTER_COMP_NAME CLUSTER_COMPONENT_NAME
    unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE POD_NAMESPACE KB_TTL
    CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=ns CLUSTER_DOMAIN=cluster.local
    SYNCERCTL_BIN=mock-syncerctl
    LOCAL=(local_sql)
    MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=unused MARIADB_PID=42 PRIMARY_HOST=primary
    POD_INDEX=1 SERVICE_ID=2 PRIMARY_SID=1 SLAVE_STATUS=""
    HAS_EXISTING_DATA=true
    clock=100 SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL=145
    SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45 POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
    DIVERGENCE_PEER="" DIVERGENCE_PEER_SINCE=0
    local_role=secondary peer_role=primary peer_pod=db-mariadb-0
    service_sid=1 sample_sid=1 sample_rc=0 local_rc=0
    binlog_pos=1-1-11 slave_pos=1-1-11 peer_gtid=1-1-10
    stored="" healthy=yes dcs=empty
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  record() { echo "$*" >> "$trace"; }
  date() { echo "$clock"; }
  wait() { record terminal-wait; }
  prestop_watchdog_log() { record "$@"; }
  lock_remote_root_writes() { record remote-lock "$1"; }
  lock_local_root_writes() { record local-lock "$1"; }
  set_fail_closed_read_only() { record read-only "$1"; }
  set_replica_read_only() { return 0; }
  local_has_user_tables() { return 0; }
  query_primary_service_server_id() { echo "$service_sid"; }
  query_local_syncer_role() { echo "$local_role"; }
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
    [ -n "$stored" ] && [ "$healthy" = yes ] || return 1
    printf 'Slave_IO_Running: Yes\nSlave_SQL_Running: Yes\nLast_IO_Errno: 0\nLast_SQL_Errno: 0\n'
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
      *"STOP SLAVE"*) record stop-slave ;;
      *) return 1 ;;
    esac
  }
  mariadb() {
    case "$*" in
      *"@@server_id, @@hostname, CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*)
        record sample "$limit"
        printf '%s\t%s\t%s\n' "$sample_sid" "$peer_pod" "$peer_gtid"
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
    if [ "$1" = dcs-leader-status ]; then
      case "$dcs" in
        absent) echo "Leader configmap is not found." >&2; return 1 ;;
        empty) echo "Leader configmap exists but leader is empty."; return 1 ;;
        active) echo "Leader is db-mariadb-1"; return 0 ;;
        timeout) return 124 ;;
      esac
    fi
    printf '%s\r\n' "$peer_role"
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

  It "05 never fences a local DCS primary with a newer heartbeat"
    local_role=primary DIVERGENCE_PEER=old
    binlog_pos=4294967294-2-550 peer_gtid=1-1-11,4294967294-2-545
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

  It "07 compares the maximum sequence across servers in each domain"
    When call gtid_state_is_covered_by "1-1-11,2-2-7" "1-1-9,2-4-7,1-3-12,1-2-10"
    The status should be success
  End

  invalid_sequences() {
    ! gtid_state_is_covered_by "1-1-+1" "1-1-2" &&
      ! gtid_state_is_covered_by "1-1-1" "1-1-2,1-2-bad" &&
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
    The contents of file "$marker" should equal "decision=divergence-deferred"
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

  It "13 treats an empty GTID column from a real peer as incomparable"
    peer_gtid=""
    When call confirm 1
    The status should be success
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
    covered
    confirm 1
  }
  It "20 clears the deferred marker after the new primary catches up"
    When call recover_coverage
    The status should be success
    The path "$marker" should not be exist
  End

  It "21 preserves a formal divergence marker when coverage returns"
    printf 'decision=divergence-deferred\nbranch=member-join\n' > "$marker"
    covered
    When call confirm 1
    The status should be success
    The contents of file "$marker" should include "branch=member-join"
  End

  It "22 preserves a concurrent writer's marker during deferral"
    mark_replication_pending() { echo "decision=divergence-pending" > "$marker"; }
    When call confirm 2
    The status should be success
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
      The contents of file "$trace" should include "sql-change-master"
      The contents of file "$trace" should include "published-replica"
    End

    It "41 keeps a connection repaired by Follow during retry backoff"
      stored=configured healthy=no
      tick() { if [ "$1" = 5 ]; then healthy=yes; fi; }
      When call run_startup wait_loop
      The status should be success
      The contents of file "$trace" should include "sleep 5"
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
      The contents of file "$trace" should include "sleep 5"
      The contents of file "$trace" should include "reason=slave-already-configured"
      The contents of file "$trace" should include "published-replica"
    End
  End
End
