# shellcheck shell=bash

Describe "MariaDB replication startup role convergence"
  ENTRYPOINT="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  # Load only the functions and dispatch blocks under test. The full script
  # initializes the data directory and starts mariadbd.
  load_entrypoint() {
    eval "$(awk '
      /^(mark_replication_pending|mark_replication_ready|mark_replication_divergence_pending)\(\) \{/ { fn=1 }
      /^(persist_gtid_divergence_evidence|gtid_state_is_covered_by|fail_closed_for_gtid_divergence)\(\) \{/ { fn=1 }
      /^(local_syncer_primary|query_local_syncer_role|replica_lock_abort_if_syncer_primary|local_primary_role_published)\(\) \{/ { fn=1 }
      /^(syncer_dcs_leader_status|query_dcs_leader|local_dcs_leader_is_self|query_aligned_slave_pos)\(\) \{/ { fn=1 }
      /^(open_ha_startup_gate|ha_startup_gate_is_closed|reconcile_pod0_ha_startup_gate_without_primary)\(\) \{/ { fn=1 }
      /^(syncer_dcs_leader_configmap_absent|pod0_dcs_uninitialized_bootstrap_allowed|publish_default_pod0_primary)\(\) \{/ { fn=1 }
      /^(retry_default_pod0_primary_bootstrap|pause_syncer_ha_temporarily)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_primary_once|configure_replication_from_primary_service_once|slave_status_is_healthy)\(\) \{/ { fn=1 }
      /^(resume_pending_syncer_ha|hold_divergence_until_promoted_or_exit|reconcile_sql_listener_for_syncer_secondary_once)\(\) \{/ { fn=1 }
      /^(block_existing_datadir_self_election_without_primary|recover_empty_existing_slave_config_once)\(\) \{/ { fn=1 }
      fn { print }
      fn && /^}$/ { fn=0 }
      /^start_ha_startup_gate_watcher$/ { dispatch=1; print "startup_role_dispatch() {"; next }
      /^# Background:/ { print "}"; exit }
      dispatch { print }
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
    unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE POD_NAMESPACE POD_NAME
    CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=ns CLUSTER_DOMAIN=cluster.local
    SYNCERCTL_BIN=mock-syncerctl
    LOCAL=(local_sql)
    MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=unused MARIADB_PID=42 PRIMARY_HOST=primary
    POD_INDEX=1 SERVICE_ID=2 PRIMARY_SID=1 SLAVE_STATUS=""
    HAS_EXISTING_DATA=true
    clock=100 SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL=145
    SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45 POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
    local_role=secondary local_role_rc=0 health_schema=no peer_role=primary peer_role_rc=0 peer_pod=db-mariadb-0
    service_sid=1 sample_sid=1 sample_ro=0 sample_rc=0 local_rc=0 alive=no
    mock_binlog_pos=1-1-11 mock_slave_pos=1-1-11 peer_gtid=1-1-10
    stored="" healthy=yes dcs=active mock_leader="$peer_pod" MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
    status_rc=0 binlog_rc=0 slave_rc=0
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
  local_health_check_schema_count_is() { [ "$health_schema" = no ] && [ "$1" = 0 ]; }
  mariadbd_listen_on_all_interfaces() { [ -f "$DATA_DIR/listening" ]; }
  expose_sql_listener_for_primary_role() {
    record expose "$1" "${2:-bootstrap}"
    rm -f "$DATA_DIR/master.info"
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
        echo "${mock_binlog_pos}${mock_slave_pos:+,$mock_slave_pos}"
        return "$local_rc" ;;
      *gtid_slave_pos*) echo "$mock_slave_pos"; return "$slave_rc" ;;
      *gtid_binlog_pos*|*gtid_binlog_state*) echo "$mock_binlog_pos"; return "$binlog_rc" ;;
      *"SHOW SLAVE STATUS"*) echo "$stored"; return "$status_rc" ;;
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
    if [ "$*" = "--host 127.0.0.1 --port 3601 getrole" ]; then
      printf '%s\r\n' "$local_role"
      return "$local_role_rc"
    fi
    record syncer "$limit" "$@"
    if [ "$1" = pause ]; then return "$pause_rc"; fi
    if [ "$1" = resume ]; then return 0; fi
    if [ "$1" = dcs-leader-status ]; then
      case "$dcs" in
        absent) echo "Leader configmap is not found." >&2; return 1 ;;
        empty) echo "Leader configmap exists but leader is empty."; return 1 ;;
        active) echo "Leader configmap exists with leader $mock_leader."; return 0 ;;
        error) echo "Leader configmap exists with leader $mock_leader."; return 2 ;;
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
  run_startup() {
    if [ "$#" -eq 0 ]; then set -- startup_role_dispatch; fi
    ( "$@" ) > "$DATA_DIR/stdout"
  }
  check_rc() {
    local expected="$1" rc=0
    shift
    "$@" >> "$DATA_DIR/stdout" || rc=$?
    [ "$rc" -eq "$expected" ]
  }
  configure_gate() {
    KB_MARIADB_HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
    HA_STARTUP_GATE_FILE="$KB_MARIADB_HA_STARTUP_GATE_FILE"
  }
  covered() { peer_gtid="$mock_binlog_pos"; }
  pod0() {
    POD_INDEX=0 SERVICE_ID=1 PRIMARY_SID="" service_sid="" sample_sid=2 peer_pod=db-mariadb-1
    mock_leader="$peer_pod" dcs=empty
    covered
  }

  It "publishes an elected former primary despite a stale Service and no master.info"
    local_role=primary
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include "fresh-bootstrap-grace"
  End

  It "retains the grace window for a new nonzero replica"
    HAS_EXISTING_DATA=false local_role=primary
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The contents of file "$trace" should include "fresh-bootstrap-grace"
    The path "$DATA_DIR/listening" should not be exist
  End

  It "allows promotion at grace expiry"
    HAS_EXISTING_DATA=false local_role=primary clock=145
    When call reconcile_sql_listener_for_syncer_primary_once
    The status should be success
    The path "$DATA_DIR/listening" should be exist
  End

  It "records a real same-source fork despite a newer writer in the domain"
    peer_gtid=1-1-10,1-3-12 peer_pod="$mock_leader.db-mariadb-headless.ns.svc"
    When call fail_closed_for_gtid_divergence
    The status should equal 0
    The output should include "GTID divergence detected"
    The file "$marker" should be exist
    The contents of file "$trace" should include "sample 10"
    The contents of file "$DATA_DIR/log/replication-divergence.log" should include "primary_gtid_binlog_state=1-1-10,1-3-12"
  End

  It "passes the GTID sample password to timeout through the environment only"
    timeout() {
      [ "$1" = 10 ] && [ "$2" = mariadb ] || return 1
      [[ "$*" != *"$MARIADB_ROOT_PASSWORD"* ]] || record password-in-argv
      [ "${MYSQL_PWD:-}" = "$MARIADB_ROOT_PASSWORD" ] && record password-from-env
      return 124
    }
    When call fail_closed_for_gtid_divergence
    The status should equal 2
    The contents of file "$trace" should equal password-from-env
  End

  Context "untrustworthy comparison"
    Parameters
      local-query
      peer-timeout
      missing-sid
      missing-host
      empty-peer-gtid
      invalid-local
      invalid-peer
      self-host
      self
      read-only
      wrong-leader
      empty-leader
      dcs-error
      dcs-timeout
      local-primary
      promotion
    End
    It "defers both isolation and runtime reconfiguration on $1"
      case "$1" in
        local-query) local_rc=1 ;;
        peer-timeout) sample_rc=124 ;;
        missing-sid) sample_sid="" ;;
        missing-host) peer_pod="" ;;
        empty-peer-gtid) peer_gtid="" ;;
        invalid-local) mock_binlog_pos=1-2-x ;;
        invalid-peer) peer_gtid=1-1-11,4294967294-x-5 ;;
        self-host) POD_NAME="$peer_pod" ;;
        self) sample_sid="$SERVICE_ID" ;;
        read-only) sample_ro=ON ;;
        wrong-leader) mock_leader="$peer_pod-extra" ;;
        empty-leader) dcs=empty ;;
        dcs-error) dcs=error ;;
        dcs-timeout) dcs=timeout ;;
        local-primary) local_role=primary ;;
        promotion) local_role=secondary local_role_rc=255 ;;
      esac
      defer_rejoin() {
        check_rc 2 fail_closed_for_gtid_divergence &&
          check_rc 1 configure_replication_from_primary_service_once
      }
      When call defer_rejoin
      The status should be success
      The path "$marker" should not be exist
      The contents of file "$trace" should not include "stop-slave"
      The contents of file "$trace" should not include "sql-change-master"
    End
  End

  Context "first lease"
    BeforeEach "pod0"
    Parameters
      default
      self-route
      restored-slave
    End
    It "starts grace on $1 publication only after an explicit NotFound"
      dcs=absent
      case "$1" in
        self-route) PRIMARY_SID=1 ;;
        restored-slave) SLAVE_STATUS=configured; touch "$DATA_DIR/master.info" ;;
      esac
      When call startup_role_dispatch
      The status should be success
      The output should include "Starting as primary"
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should equal 145
      The contents of file "$trace" should include "dcs-leader-status --configmap db-mariadb-leader -n ns"
      The contents of file "$trace" should include " bootstrap"
      The contents of file "$trace" should not include "no-primary-existing-datadir"
      The file "$DATA_DIR/.replication-ready" should be exist
      The path "$DATA_DIR/master.info" should not be exist
    End
  End

  Context "pod-0 restored with a stored replica connection"
    restored_replica() {
      pod0
      unset MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS
      SLAVE_STATUS=configured stored=configured healthy=no sample_rc=124
      touch "$DATA_DIR/master.info"
    }
    BeforeEach "restored_replica"

    It "uses the first confirmed NotFound without a second DCS lookup"
      dcs=absent
      When call run_startup
      The status should be success
      The contents of file "$trace" should equal "sample 10
syncer 3 dcs-leader-status --configmap db-mariadb-leader -n ns
expose stale-slave-no-primary bootstrap"
      The file "$DATA_DIR/.replication-ready" should be exist
    End

    Parameters
      bootstrap ""
      bootstrap 1
      replica 2
    End
    It "rechecks the Service and DCS after API errors outlast the retry budget (SID '$2')"
      dcs=error recovered_sid="$2"
      tick() {
        if [ -f "$DATA_DIR/.replication-pending" ]; then
          dcs=absent service_sid="$recovered_sid"
          if [ "$service_sid" = 2 ]; then healthy=yes; fi
        else
          SECONDS=$no_primary_deadline
        fi
      }
      When call run_startup
      The status should be success
      The contents of file "$trace" should include "read-only no-primary-existing-datadir"
      The file "$DATA_DIR/.replication-ready" should be exist
      if [ "$1" = bootstrap ]; then
        The contents of file "$trace" should include "expose stale-slave-no-primary bootstrap"
        The path "$DATA_DIR/master.info" should not be exist
      else
        The contents of file "$trace" should include published-replica
        The contents of file "$trace" should not include expose
        The file "$DATA_DIR/master.info" should be exist
      fi
    End
  End

  It "requires a fenced promotion when the Service routes to the DCS leader"
    PRIMARY_SID="$SERVICE_ID" mock_leader=db-mariadb-1
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "expose primary-service-route fenced-promotion"
    The file "$DATA_DIR/.replication-ready" should be exist
  End

  Context "unauthorized self routes"
    Parameters
      0 active
      0 empty
      0 error
      0 timeout
      1 absent
    End
    It "returns pod-$1 to topology selection when the ConfigMap probe reports $2"
      if [ "$1" = 0 ]; then pod0; fi
      PRIMARY_SID="$SERVICE_ID" service_sid="$SERVICE_ID" dcs="$2"
      tick() { exit 77; }
      When call run_startup
      The status should equal 77
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should not include expose
      The contents of file "$trace" should not include sql-change-master
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End

  It "does not erase a stored replica on a stale pod-0 self route"
    pod0
    PRIMARY_SID=1 SLAVE_STATUS=configured dcs=active sample_rc=124
    touch "$DATA_DIR/master.info"
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "no-primary-existing-datadir"
    The contents of file "$trace" should include published-replica
    The contents of file "$trace" should not include expose
    The file "$DATA_DIR/master.info" should be exist
  End

  It "keeps the default bootstrap blocked by master.info even after a retry"
    pod0
    touch "$DATA_DIR/master.info"
    dcs=absent
    tick() { exit 77; }
    When call run_startup
    The status should equal 77
    The contents of file "$trace" should not include expose
  End

  It "defers a failed DCS probe and rechecks bootstrap on the next iteration"
    pod0
    dcs=timeout
    tick() { dcs=absent; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should include "expose default-pod0-primary"
  End

  It "accepts local promotion even while the Service keeps routing to a peer"
    sample_ro=1
    tick() { local_role=primary; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary fenced-promotion"
    The contents of file "$trace" should not include sql-change-master
    The path "$marker" should not be exist
  End

  Context "local replication cursor"
    Parameters
      open
      closed
    End
    It "waits for the former primary's domain with the HA gate $1"
      configure_gate
      if [ "$1" = open ]; then touch "$HA_STARTUP_GATE_FILE"; fi
      mock_slave_pos=2-2-7 peer_gtid=1-1-11,2-2-7
      tick() {
        [ "$1" = 3 ] && ! grep -q sql-change-master "$trace" || exit 91
        mock_slave_pos="$peer_gtid"
      }
      When call run_startup
      The status should be success
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should include sql-change-master
      The contents of file "$trace" should include published-replica
    End
  End

  It "skips a custom heartbeat domain only across nodes, never for the local cursor"
    MARIADB_HEARTBEAT_GTID_DOMAIN=99
    mock_binlog_pos=1-1-11,99-2-4 peer_gtid=1-1-11,99-2-1
    tick() { mock_slave_pos="$mock_binlog_pos"; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "sleep 3"
    The contents of file "$trace" should include sql-change-master
    The path "$marker" should not be exist
  End

  It "reuses Follow's healthy connection without resetting a lagging heartbeat cursor"
    stored=configured
    mock_binlog_pos=1-1-11,4294967294-1-550 peer_gtid=1-1-11,4294967294-1-545
    When call run_startup
    The status should be success
    The contents of file "$trace" should include published-replica
    The contents of file "$trace" should not include sql-change-master
    The contents of file "$trace" should not include sleep
  End

  It "reconfigures an unhealthy connection after checking its current state"
    covered
    stored=configured healthy=no
    When call run_startup
    The status should be success
    The contents of file "$trace" should include sql-change-master
    The contents of file "$trace" should include published-replica
  End

  Context "transient SQL failures"
    Parameters
      status
      verbose
      slave
      binlog
      local-state
      sample
    End
    It "discards partial $1 output and reuses a connection repaired during backoff"
      covered
      case "$1" in
        status) status_rc=1 ;;
        verbose) stored=configured healthy=no verbose_rc=124 verbose_partial=partial ;;
        slave) slave_rc=1 ;;
        binlog) binlog_rc=1 ;;
        local-state) local_rc=1 ;;
        sample) sample_rc=124 ;;
      esac
      tick() {
        [ "$1" = 3 ] || exit 91
        status_rc=0 verbose_rc=0 binlog_rc=0 slave_rc=0 local_rc=0 sample_rc=0
        stored=configured healthy=yes
      }
      When call run_startup
      The status should be success
      The contents of file "$trace" should include "sleep 3"
      The contents of file "$trace" should not include sql-change-master
      The contents of file "$trace" should include published-replica
    End
  End

  It "checks for promotion again after querying the local cursor"
    covered
    query_local_syncer_role() { if [ -f "$DATA_DIR/elected" ]; then echo primary; else echo secondary; fi; }
    query_aligned_slave_pos() { touch "$DATA_DIR/elected"; echo "$mock_slave_pos"; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should not include sql-change-master
    The contents of file "$trace" should include "expose syncer-promoted-primary"
  End

  It "prevents runtime reconfiguration with an incomplete local cursor"
    covered
    mock_slave_pos=""
    When call configure_replication_from_primary_service_once
    The status should equal 1
    The contents of file "$trace" should not include sql-change-master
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
  It "propagates timeout, SQL error and successful empty results from the real verbose query"
    When call verbose_query_exit_codes
    The status should be success
  End

  start_pod0_without_heartbeat() {
    local initial_dcs="$dcs"
    pod0
    dcs="$initial_dcs"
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

  It "lets syncer clear the previous generation's ConfigMap before pod-0 bootstraps"
    HAS_EXISTING_DATA=false dcs=active peer_role=secondary
    When call start_pod0_without_heartbeat
    The status should be success
    The contents of file "$trace" should include "read-only wait-primary-loop-entry"
    The contents of file "$trace" should include "gate-observed 106"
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
    PRIMARY_SID=2 service_sid=2 mock_slave_pos=""
    tick() { :; }
    run_startup startup_role_dispatch && [ ! -f "$HA_STARTUP_GATE_FILE" ] || return 1

    # Restart pod-0 before the first Promote created the heartbeat table.
    rm -f "$DATA_DIR/.sql-listener-ready"
    HAS_EXISTING_DATA=true dcs=empty
    start_pod0_without_heartbeat
  }
  It "keeps replicas gated but allows the first promotion with an existing empty leader"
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
  check_role_exit_codes() {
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
  It "strips CRLF and preserves getrole errors, including timeouts with partial output"
    When call check_role_exit_codes
    The status should be success
  End

  It "defers unknown roles during reconfiguration until the election completes"
    promotion_in_progress
    covered
    tick() { local_role=primary local_role_rc=0; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "replica-lock-abort-on-syncer-role-uncertain"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include sql-change-master
  End

  It "allows a new replica to replay heartbeat DDL behind its closed gate"
    configure_gate
    HAS_EXISTING_DATA=false local_role_rc=255 mock_slave_pos=""
    When call run_startup
    The status should be success
    The contents of file "$trace" should include start-sql-thread
    The file "$HA_STARTUP_GATE_FILE" should not be exist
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
  It "interrupts replica fencing during promotion and resumes the confirmed role on the next probe"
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
    PRIMARY_SID="$1" HAS_EXISTING_DATA=false mock_slave_pos="" dcs=active peer_role=primary
    tick() {
      [ ! -f "$HA_STARTUP_GATE_FILE" ] || exit 97
      if [ "$1" = 3 ]; then
        [ "${_peer_primary_seen:-false}" = true ] || exit 96
        service_sid=2
      fi
    }
    run_startup startup_role_dispatch
  }
  It "keeps a rebuilt pod-0 gated when the Service disappears after the initial primary probe"
    When call rebuild_during_service_gap 2
    The status should be success
    The contents of file "$trace" should not include "getrole"
    The contents of file "$trace" should not include "pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "published-replica"
    The file "$HA_STARTUP_GATE_FILE" should not be exist
  End

  It "checks the live DCS leader when the Service is unavailable from startup"
    When call rebuild_during_service_gap ""
    The status should be success
    The contents of file "$trace" should include "syncer 3 --port 3601 --host db-mariadb-1.db-mariadb-headless.ns.svc.cluster.local getrole"
    The contents of file "$trace" should not include "pod0-no-primary-dcs-reconcile"
    The contents of file "$trace" should include "sql-change-master"
    The contents of file "$trace" should include "published-replica"
    The file "$HA_STARTUP_GATE_FILE" should not be exist
  End

  It "retries an unreachable old leader once before allowing stale ConfigMap cleanup"
    HAS_EXISTING_DATA=false dcs=active peer_role="" peer_role_rc=124
    When call start_pod0_without_heartbeat
    The status should be success
    The contents of file "$trace" should include "gate-observed 106"
    The contents of file "$trace" should include "expose default-pod0-primary"
  End

  quarantine_startup() {
    local site="$1"
    SLAVE_STATUS=configured alive=yes MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
    case "$site" in
      1) pod0; PRIMARY_SID=2; MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=10 ;;
      2|2b) pod0; sample_rc=124 ;;
      3|3b) sample_rc=124 ;;
      4) SLAVE_STATUS="" ;;
    esac
    dcs=active peer_gtid=1-1-10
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
      4 wait-primary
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

  It "continues quarantine after marker removal until the listener is writable"
    alive=yes
    touch "$marker" "$DATA_DIR/.syncer-ha-resume-pending"
    tick() {
      if [ -f "$marker" ]; then rm "$marker"; else local_role=primary; fi
    }
    When call run_startup hold_divergence_until_promoted_or_exit
    The status should be success
    The contents of file "$trace" should include "syncer 3 resume"
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The file "$DATA_DIR/.primary-read-write-ready" should be exist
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
    HAS_EXISTING_DATA=false dcs=active mock_leader=db-mariadb-0
    case "$1" in
      primary-service-route) PRIMARY_SID=1 ;;
      stale-slave-no-primary) SLAVE_STATUS=configured ;;
    esac
    expose_sql_listener_for_primary_role() { record expose "$@"; return 1; }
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
      The contents of file "$trace" should include "expose $1 fenced-promotion"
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
    if [ "$event" = restore ]; then SLAVE_STATUS=configured; touch "$DATA_DIR/master.info"; fi
    # Exercise the real pause, recovery record and listener publication.
    eval "$(awk '/^expose_sql_listener_for_primary_role\(\) \{/ { fn=1 } fn { print } fn && /^}$/ { exit }' "$ENTRYPOINT")"
    stop_mariadbd_process() { record stop; }
    start_mariadbd_process() { touch "$DATA_DIR/listening"; }
    wait_for_mariadb_local() { return 0; }
    reset_semisync_master_ack_receiver_if_enabled() { :; }
    ensure_semisync_primary_role() { return 0; }
    local_sql() { [ "$2" != "STOP SLAVE; RESET SLAVE ALL;" ] || rm -f "$DATA_DIR/master.info"; }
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

  It "retries a failed pause with the original restored master.info still present"
    When call run_startup bootstrap_after_pause_timeout restore
    The status should be success
    The contents of file "$trace" should include "retry restore"
    The contents of file "$trace" should include "no-dcs-check"
    The file "$DATA_DIR/.replication-ready" should be exist
    The path "$DATA_DIR/master.info" should not be exist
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
