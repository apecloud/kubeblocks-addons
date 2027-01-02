# shellcheck shell=bash

Describe "MariaDB replication startup role convergence"
  ENTRYPOINT="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  # Load only the functions and dispatch blocks under test. The full script
  # initializes the data directory and starts mariadbd.
  load_entrypoint() {
    eval "$(awk '
      /^(mark_replication_pending|mark_replication_ready|mark_replication_divergence_pending)\(\) \{/ { fn=1 }
      /^(persist_gtid_divergence_evidence|gtid_state_is_covered_by|fail_closed_for_gtid_divergence)\(\) \{/ { fn=1 }
      /^(query_local_gtid|local_syncer_primary|query_local_syncer_role|local_syncer_allows_replica_reconfigure|local_primary_role_published)\(\) \{/ { fn=1 }
      /^(syncer_dcs_leader_status|query_dcs_leader|query_aligned_slave_pos|hold_divergence_until_promoted_or_exit)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_secondary_once|recover_empty_existing_slave_config_once|block_existing_datadir_self_election_without_primary)\(\) \{/ { fn=1 }
      /^(syncer_dcs_leader_configmap_absent|pod0_dcs_uninitialized_bootstrap_allowed|publish_default_pod0_primary)\(\) \{/ { fn=1 }
      /^(reconcile_sql_listener_for_syncer_primary_once|configure_replication_from_primary_service_once|slave_status_is_healthy)\(\) \{/ { fn=1 }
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
    HA_STARTUP_GATE_FILE="$DATA_DIR/gate"
    unset MARIADB_HEARTBEAT_GTID_DOMAIN
    CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=ns POD_NAME=db-mariadb-1
    SYNCERCTL_BIN="$DATA_DIR/syncerctl"
    touch "$SYNCERCTL_BIN" "$HA_STARTUP_GATE_FILE"
    chmod +x "$SYNCERCTL_BIN"
    LOCAL=(local_sql)
    SOCK=/mock MARIADB_INTERNAL_ROOT_USER=internal
    MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=unused MARIADB_PID=42 PRIMARY_HOST=primary
    POD_INDEX=1 SERVICE_ID=2 PRIMARY_SID=1 SLAVE_STATUS=""
    HAS_EXISTING_DATA=true
    clock=100 SYNCER_PRIMARY_BOOTSTRAP_GRACE_UNTIL=145
    SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45 POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
    local_role=secondary local_role_rc=0 health_schema=no peer_pod=db-mariadb-0
    service_sid=1 sample_sid=1 sample_ro=0 sample_rc=0 local_rc=0 alive=no
    mock_binlog_pos=1-1-11 mock_slave_pos=1-1-11 peer_gtid=1-1-10
    stored="" healthy=yes dcs=active mock_leader="$peer_pod" MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  record() { echo "$*" >> "$trace"; }
  date() { echo "$clock"; }
  kill() { [ "$*" = "-0 $MARIADB_PID" ] && [ "$alive" = yes ]; }
  wait() { record terminal-wait; return 42; }
  prestop_watchdog_log() { record "$@"; }
  lock_remote_root_writes() { record remote-lock "$1"; }
  lock_local_root_writes() { record local-lock "$1"; }
  set_fail_closed_read_only() { record read-only "$1"; }
  set_replica_read_only() { return 0; }
  query_primary_service_server_id() { echo "$service_sid"; }
  local_health_check_schema_present() { [ "$health_schema" = yes ]; }
  mariadbd_listen_on_all_interfaces() { [ -f "$DATA_DIR/listening" ]; }
  expose_sql_listener_for_primary_role() {
    record expose "$1"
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
    [ -n "$stored" ] || return "${status_rc:-0}"
    local running=Yes
    [ "$healthy" = yes ] || running=No
    printf 'Slave_IO_Running: %s\nSlave_SQL_Running: %s\nLast_IO_Errno: 0\nLast_SQL_Errno: 0\n' "$running" "$running"
  }
  local_sql() {
    case "$2" in
      *CONCAT_WS*gtid_binlog_state*gtid_slave_pos*)
        echo "$mock_binlog_pos${mock_slave_pos:+,$mock_slave_pos}"; return "$local_rc" ;;
      *gtid_slave_pos*gtid_binlog_pos*)
        record cursor; echo "$mock_slave_pos|$mock_binlog_pos"; return "${cursor_rc:-0}" ;;
      *"SHOW SLAVE STATUS"*) echo "$stored" ;;
      *"CHANGE MASTER"*) record sql-change-master; stored=configured; healthy=yes ;;
      *"STOP SLAVE"*) record stop-slave ;;
    esac
  }
  mariadb() {
    case "$*" in
      *" -S /mock "*) local_sql -e "${!#}" ;;
      *"@@server_id, @@hostname, UPPER(CAST(@@global.read_only AS CHAR)), CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*)
        [ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] && [[ "$*" != *-p* ]] || return 1
        record sample
        printf '%s\t%s\t%s\t%s\n' "$sample_sid" "$peer_pod" "$sample_ro" "$peer_gtid"
        return "$sample_rc" ;;
      *"@@server_id;"*) echo "$service_sid" ;;
      *) return 1 ;;
    esac
  }
  timeout() {
    shift
    if [ "$1" = mariadb ]; then shift; mariadb "$@"; return; fi
    [ "$1" = "$SYNCERCTL_BIN" ] || return 1
    shift
    if [ "$*" = "--host 127.0.0.1 --port 3601 getrole" ]; then
      printf '%s\r\n' "$local_role"
      return "$local_role_rc"
    fi
    [ "$1" = dcs-leader-status ] || return 1
    local prefix="syncer DCS leader configmap db-mariadb-leader"
    case "$dcs" in
      absent) echo "$prefix is not found."; return 1 ;;
      empty) echo "$prefix exists but leader is empty."; return 1 ;;
      active) echo "$prefix exists with leader $mock_leader." ;;
      error) echo "$prefix exists with leader $mock_leader."; return 2 ;;
      timeout) return 124 ;;
    esac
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
  covered() { peer_gtid="$mock_binlog_pos"; }
  pod0() {
    POD_NAME=db-mariadb-0 POD_INDEX=0 SERVICE_ID=1 PRIMARY_SID="" service_sid="" sample_sid=2 peer_pod=db-mariadb-1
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

  It "samples with MYSQL_PWD only and detects a fork despite a newer writer in the domain"
    peer_gtid=1-1-10,1-3-12 peer_pod="$mock_leader.db-mariadb-headless.ns.svc"
    When call fail_closed_for_gtid_divergence
    The status should equal 0
    The output should include "GTID divergence detected"
    The file "$marker" should be exist
    The contents of file "$trace" should include "sample"
    The contents of file "$DATA_DIR/log/replication-divergence.log" should include "primary_gtid_binlog_state=1-1-10,1-3-12"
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
      promotion
      failed-primary
      local-primary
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
        promotion) local_role="promotion in progress" local_role_rc=255 ;;
        failed-primary) local_role=primary local_role_rc=1 ;;
        local-primary) local_role=primary ;;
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

  It "rejects a stale self route even when getrole fails with primary output"
    pod0
    PRIMARY_SID=1 service_sid=1 local_role=primary local_role_rc=124
    tick() { exit 77; }
    When call run_startup
    The status should equal 77
    The contents of file "$trace" should not include expose
  End

  It "leaves a failed confirmed-primary publication pending for runtime repair"
    PRIMARY_SID="$SERVICE_ID" local_role=primary
    expose_sql_listener_for_primary_role() { record expose "$1"; return 1; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "expose primary-service-route"
    The contents of file "$trace" should not include terminal-wait
    The file "$DATA_DIR/.replication-pending" should be exist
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

  It "keeps retrying until default publication actually succeeds"
    pod0
    dcs=timeout
    tick() { dcs=absent; }
    expose_sql_listener_for_primary_role() {
      [ "$clock" -gt 103 ] || return 1
      touch "$DATA_DIR/listening" "$DATA_DIR/.primary-read-write-ready"
    }
    When call run_startup
    The status should be success
    The file "$DATA_DIR/.replication-ready" should be exist
    The path "$DATA_DIR/.replication-pending" should not be exist
  End

  It "accepts local promotion even while the Service keeps routing to a peer"
    sample_ro=1
    tick() { local_role=primary; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include sql-change-master
    The path "$marker" should not be exist
  End

  Context "local replication cursor"
    Parameters
      open
      closed
    End
    It "waits for the former primary's domain with the HA gate $1"
      if [ "$1" = closed ]; then rm "$HA_STARTUP_GATE_FILE"; health_schema=yes; fi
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
    stored=configured sample_ro=OFF
    mock_binlog_pos=1-1-11,4294967294-1-550 peer_gtid=1-1-11,4294967294-1-545
    When call run_startup
    The status should be success
    The contents of file "$trace" should include published-replica
    The contents of file "$trace" should not include sql-change-master
    The contents of file "$trace" should not include sleep
  End

  Context "no running Follow to wait for"
    Parameters
      no-table
      unreachable
      no-tool
    End
    It "bypasses cursor waiting on $1"
      covered
      mock_slave_pos=1-1-9
      case "$1" in
        no-table) rm "$HA_STARTUP_GATE_FILE"; local_role="database is not ready" local_role_rc=1 ;;
        unreachable) local_role="" local_role_rc=124 ;;
        no-tool) rm "$SYNCERCTL_BIN"; query_dcs_leader() { echo "$mock_leader"; } ;;
      esac
      When call run_startup
      The status should be success
      The contents of file "$trace" should include sql-change-master
      The contents of file "$trace" should not include sleep
    End
  End

  Context "incomplete local SQL samples"
    Parameters
      status
      cursor
    End
    It "rechecks Follow after a $1 error without resetting the connection"
      covered
      if [ "$1" = status ]; then status_rc=1; else cursor_rc=124; fi
      tick() { stored=configured; }
      When call run_startup
      The status should be success
      The contents of file "$trace" should include published-replica
      The contents of file "$trace" should not include sql-change-master
    End
  End

  It "defers runtime reconfiguration while Follow aligns the local cursor"
    covered
    mock_slave_pos=1-1-8
    When call configure_replication_from_primary_service_once
    The status should equal 1
    The contents of file "$trace" should include cursor
    The contents of file "$trace" should not include sql-change-master
  End

  It "reuses healthy replication established during a runtime probe"
    covered
    stored=configured
    When call configure_replication_from_primary_service_once
    The status should equal 0
    The contents of file "$trace" should include published-replica
    The contents of file "$trace" should not include cursor
    The contents of file "$trace" should not include sql-change-master
  End

  It "rechecks local authority after cursor sampling before CHANGE MASTER"
    covered
    query_local_syncer_role() { if [ -f "$DATA_DIR/elected" ]; then echo primary; else echo secondary; fi; }
    query_aligned_slave_pos() { touch "$DATA_DIR/elected"; echo "$mock_slave_pos"; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The contents of file "$trace" should not include sql-change-master
  End

  quarantine_startup() {
    local site="$1"
    SLAVE_STATUS=configured alive=yes MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=0
    case "$site" in
      1) pod0; PRIMARY_SID=2; MARIADB_NO_PRIMARY_RETRY_BUDGET_SECONDS=10 ;;
      2|2b) pod0; sample_rc=124 ;;
      3|3b) sample_rc=124 ;;
      4) SLAVE_STATUS="" mock_slave_pos=1-1-8 ;;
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
      The contents of file "$trace" should not include cursor
      The contents of file "$trace" should not include "sql-change-master"
      The contents of file "$trace" should not include "start-slave"
      The contents of file "$trace" should not include "sleep 5"
      The contents of file "$trace" should not include "terminal-wait"
      The file "$DATA_DIR/.replication-ready" should be exist
      The path "$marker" should not be exist
    End
  End

  It "holds a fork confirmed after attempting to publish new replication"
    covered
    alive=yes
    publish_replica_after_rejoin_ready() { peer_gtid=1-1-10; return 1; }
    tick() { [ -f "$marker" ] || exit 91; local_role=primary; }
    When call run_startup
    The status should be success
    The contents of file "$trace" should include "divergence-quarantine-enter label=new-slave-config"
    The file "$DATA_DIR/.primary-read-write-ready" should be exist
    The path "$marker" should not be exist
  End

  It "continues quarantine after marker removal until the listener is writable"
    alive=yes
    touch "$marker"
    tick() {
      if [ -f "$marker" ]; then rm "$marker"; else local_role=primary; fi
    }
    When call run_startup hold_divergence_until_promoted_or_exit
    The status should be success
    The contents of file "$trace" should include "expose syncer-promoted-primary"
    The file "$DATA_DIR/.primary-read-write-ready" should be exist
  End

  It "waits for shutdown without publishing if preStop starts in quarantine"
    alive=yes local_role=primary
    touch "$marker" "$DATA_DIR/.prestop-fence-started"
    When call run_startup hold_divergence_until_promoted_or_exit shutdown
    The status should equal 42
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

  It "returns mariadbd's exit status from a top-level divergence hold"
    SLAVE_STATUS=configured
    When call run_startup
    The status should equal 42
    The contents of file "$trace" should include terminal-wait
    The contents of file "$trace" should not include check-replica
  End
End
