# shellcheck shell=bash

Describe "MariaDB HA pause and primary write publication"
  entry="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  setup() {
    DATA_DIR=$(mktemp -d)
    trace="$DATA_DIR/events"
    pending="$DATA_DIR/.syncer-ha-resume-pending"
    listener="$DATA_DIR/.sql-listener-ready"
    writable="$DATA_DIR/.primary-read-write-ready"
    prestop="$DATA_DIR/.prestop-fence-started"
    unset SYNCER_HA_RESUME_PENDING_FILE SYNCER_DCS_LEADER_CONFIGMAP_NAME KB_CLUSTER_COMP_NAME CLUSTER_COMPONENT_NAME
    unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE REDIS_COMPONENT_NAME
    CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=cluster-ns POD_NAMESPACE=ns
    POD_NAME=db-mariadb-1 POD_INDEX=1 HAS_EXISTING_DATA=true SERVICE_ID=2 MARIADB_PID=42
    SYNCERCTL_BIN=mock-syncerctl
    LOCAL=(sql)
    mock_leader="$POD_NAME" dcs_rc=0 pause_rc=0 failures=0 resumes=0
    answer=primary answer_rc=0 read_only=ON
    : > "$trace"
    eval "$(awk '
      /^(syncer_dcs_leader_status|query_dcs_leader|syncer_dcs_leader_configmap_absent|pod0_dcs_uninitialized_bootstrap_allowed|wait_for_mariadbd_with_role_reconcile)\(\) \{/ { fn=1 }
      /^(resume_pending_syncer_ha|pause_syncer_ha_temporarily|local_dcs_leader_is_self|query_local_syncer_role|local_syncer_primary)\(\) \{/ { fn=1 }
      /^(mark_replication_ready|mark_replication_pending|set_primary_read_write|fail_primary_read_write_gate)\(\) \{/ { fn=1 }
      /^(expose_sql_listener_for_primary_role|reconcile_sql_listener_for_syncer_primary_once|local_primary_role_published|hold_divergence_until_promoted_or_exit)\(\) \{/ { fn=1 }
      /^(replica_lock_abort_if_syncer_primary|reconcile_pod0_ha_startup_gate_without_primary)\(\) \{/ { fn=1 }
      fn { print }
      /^}$/ { fn=0 }
      /^start_ha_startup_gate_watcher$/ { dispatch=1; print "startup_role_dispatch() {"; next }
      /^# Background:/ { print "}"; exit }
      dispatch { print }
    ' "$entry")"
  }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  record() { echo "$*" >> "$trace"; }
  prestop_watchdog_log() { echo "$*" >> "$DATA_DIR/watchdog"; }
  sleep() { :; }
  wait() { record wait; return 1; }
  kill() { [ "$*" = "-0 $MARIADB_PID" ] && [ ! -f "$DATA_DIR/rebound" ]; }
  pause_syncer_for_prestop() { record prestop-pause; }
  open_ha_startup_gate() { :; }
  query_primary_service_server_id() { :; }
  mariadbd_listen_on_all_interfaces() { [ -f "$DATA_DIR/rebound" ]; }
  start_mariadbd_process() { record start "$1"; touch "$DATA_DIR/rebound"; }
  stop_mariadbd_process() { record stop; }
  wait_for_mariadb_local() { return 0; }
  reset_semisync_master_ack_receiver_if_enabled() { :; }
  ensure_semisync_primary_role() { record semisync; }
  lock_remote_root_writes() { record lock-remote; }
  lock_local_root_writes() { record lock-local; }
  set_fail_closed_read_only() { read_only=ON; record readonly; }
  unlock_local_root_writes() { record unlock-local; }
  unlock_remote_root_writes() { record unlock-remote; }
  primary_internal_root_write_ready() { record write-probe; }
  sql() {
    case "$2" in
      "STOP SLAVE; RESET SLAVE ALL;")
        [ -f "$listener" ] || record missing-listener
        rm -f "$DATA_DIR/master.info"
        record reset ;;
      "SET GLOBAL read_only = 0;") read_only=OFF; record open ;;
      *) return 1 ;;
    esac
  }
  timeout() {
    case "$*" in
      "10 mariadb "*"SELECT @@server_id;") return 1 ;;
      "30 mock-syncerctl pause")
        [ -f "${SYNCER_HA_RESUME_PENDING_FILE:-$pending}" ] || record missing-pending
        record pause
        if [ "$pause_rc" = 255 ]; then echo "${pause_error:-dial tcp 127.0.0.1:3601: connect: connection refused}" >&2; fi
        return "$pause_rc" ;;
      "3 mock-syncerctl resume")
        resumes=$((resumes + 1))
        if [ -f "$writable" ]; then record resume-ready; else record resume; fi
        [ "${race:-}" != prestop ] || touch "$prestop"
        [ "$resumes" -gt "$failures" ] ;;
      "3 mock-syncerctl dcs-leader-status"*)
        record "$*"
        if [ "${4:-}" != --configmap ]; then
          echo "syncer DCS leader configmap name is unknown."
          return 2
        fi
        if [ "$dcs_rc" = 1 ]; then echo "Leader configmap is not found."; return 1; fi
        printf '  configmap db exists with leader %s.\r\n' "$mock_leader"
        echo "ignored stderr warning" >&2
        return "$dcs_rc" ;;
      "3 mock-syncerctl --host 127.0.0.1 --port 3601 getrole")
        record getrole
        printf '%s\r\n' "$answer"
        return "$answer_rc" ;;
      *) record unexpected "$*"; return 99 ;;
    esac
  }

  It "does not resume without a record"
    When call resume_pending_syncer_ha
    The status should be success
    The contents of file "$trace" should be blank
  End

  unwritable_pause() { pause_syncer_ha_temporarily test 2>/dev/null; }
  It "refuses to pause if it cannot create the recovery record"
    SYNCER_HA_RESUME_PENDING_FILE="$DATA_DIR/missing/pending"
    When call unwritable_pause
    The status should be failure
    The contents of file "$trace" should be blank
  End

  It "records a pause before the request and keeps the record after timeout"
    pause_rc=124
    When call pause_syncer_ha_temporarily test
    The status should equal 124
    The contents of file "$trace" should equal pause
    The file "$pending" should be exist
  End

  restore_pause() {
    SYNCER_HA_RESUME_PENDING_FILE="$DATA_DIR/custom"
    ( pause_syncer_ha_temporarily previous ) || return 1
    [ -f "$SYNCER_HA_RESUME_PENDING_FILE" ] || return 1
    failures=2
    resume_pending_syncer_ha
  }
  It "recovers a previous shell's pause on the third resume attempt"
    When call restore_pause
    The status should be success
    The variable resumes should equal 3
    The path "$DATA_DIR/custom" should not be exist
    The contents of file "$trace" should not include missing-pending
  End

  retry_after_publication() {
    failures=3
    expose_sql_listener_for_primary_role test fenced-promotion || return 1
    [ "$resumes" = 3 ] && [ -f "$pending" ] && [ -f "$writable" ] || return 1
    kill() { [ "$resumes" -eq 3 ]; }
    wait() { return 0; }
    reconcile_sql_listener_for_syncer_secondary_once() { [ ! -f "$pending" ] || record late-resume; }
    wait_for_mariadbd_with_role_reconcile
  }
  It "keeps a published primary writable and retries a failed resume on the next tick"
    When call retry_after_publication
    The status should be success
    The variable resumes should equal 4
    The contents of file "$trace" should not include late-resume
    The path "$pending" should not be exist
    The file "$writable" should be exist
  End

  retry_during_startup() {
    local PRIMARY_SID="" SLAVE_STATUS="" failures=3
    # Lose the control port between rebind and the post-open role check.
    wait_for_mariadb_local() { answer_rc=124; }
    sleep() {
      [ "$1" = 3 ] || return 0
      case "$answer_rc:$resumes" in
        124:3)
          [ "$read_only" = ON ] && [ -f "$pending" ] && [ ! -f "$writable" ] || exit 91
          answer_rc=0 answer=secondary ;;
        0:4)
          # Only a resumed HA cycle can promote the read-only server again.
          [ "$answer" = secondary ] && [ ! -f "$pending" ] || exit 92
          answer=primary ;;
        *) exit 93 ;;
      esac
    }
    ( startup_role_dispatch )
  }
  It "resumes HA in the startup wait loop after a failed rebind publication exhausts three retries"
    When call retry_during_startup
    The status should be success
    The output should include "Starting as primary after syncer promoted this pod"
    The contents of file "$DATA_DIR/watchdog" should include "dcs-primary-changed-after-open"
    The file "$writable" should be exist
    The file "$DATA_DIR/.replication-ready" should be exist
    The path "$pending" should not be exist
  End

  check_prestop() {
    touch "$pending" "$prestop"
    if resume_pending_syncer_ha; then return 1; fi
    [ "$resumes" = 0 ] || return 1
    rm "$prestop"
    race=prestop
    ! resume_pending_syncer_ha
  }
  It "honors preStop before resume and pauses again if preStop races the response"
    When call check_prestop
    The status should be success
    The variable resumes should equal 1
    The contents of file "$trace" should include prestop-pause
    The file "$pending" should be exist
  End

  It "checks leader ownership then the live role before and after unlocking root, resuming last"
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should be success
    The contents of file "$trace" should equal "pause
stop
start 0.0.0.0
reset
semisync
3 mock-syncerctl dcs-leader-status --configmap db-mariadb-leader -n ns
open
getrole
unlock-local
unlock-remote
getrole
write-probe
resume-ready"
    The file "$writable" should be exist
    The path "$pending" should not be exist
  End

  It "does not restart an existing wildcard listener with a missing marker"
    touch "$DATA_DIR/rebound" "$pending"
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should be success
    The contents of file "$trace" should equal "reset
semisync
getrole
open
getrole
unlock-local
unlock-remote
getrole
write-probe
resume-ready"
    The file "$listener" should be exist
  End

  It "derives the leader ConfigMap and pod from the OSS cluster and component names"
    unset POD_NAME CLUSTER_NAMESPACE
    When call local_dcs_leader_is_self
    The status should be success
    The contents of file "$trace" should equal "3 mock-syncerctl dcs-leader-status --configmap db-mariadb-leader -n ns"
  End

  It "uses the explicit ConfigMap verbatim and prefers KB_NAMESPACE"
    SYNCER_DCS_LEADER_CONFIGMAP_NAME=custom KB_NAMESPACE=other
    When call local_dcs_leader_is_self
    The status should be success
    The contents of file "$trace" should equal "3 mock-syncerctl dcs-leader-status --configmap custom -n other"
  End

  It "keeps an existing leader suffix and falls back to the cluster namespace"
    KB_CLUSTER_COMP_NAME=other-leader
    unset POD_NAMESPACE
    When call local_dcs_leader_is_self
    The status should be success
    The contents of file "$trace" should equal "3 mock-syncerctl dcs-leader-status --configmap other-leader -n cluster-ns"
  End

  It "leaves resolution to syncerctl with only POD_NAME and rejects an unknown ConfigMap"
    unset CLUSTER_NAME COMPONENT_NAME CLUSTER_NAMESPACE POD_NAMESPACE
    When call local_dcs_leader_is_self
    The status should equal 1
    The contents of file "$trace" should equal "3 mock-syncerctl dcs-leader-status"
  End

  check_leader() {
    unset POD_NAME CLUSTER_NAME COMPONENT_NAME
    mock_leader=""
    if local_dcs_leader_is_self; then return 1; fi
    [ ! -s "$trace" ] || return 1
    KB_CLUSTER_NAME=db KB_COMP_NAME=mariadb mock_leader=db-mariadb-1 dcs_rc=2
    if local_dcs_leader_is_self; then return 1; fi
    dcs_rc=0
    local_dcs_leader_is_self
  }
  It "rejects empty pod names and failed leader probes with valid-looking stdout"
    When call check_leader
    The status should be success
  End

  It "rejects a different DCS leader before opening read_only"
    mock_leader=db-mariadb-0
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should equal 1
    The contents of file "$trace" should not include open
    The contents of file "$trace" should include resume
    The path "$writable" should not be exist
  End

  Context "post-open role changes"
    Parameters
      secondary 0
      primary 255
    End
    It "keeps root locked on a post-open role of $1 with exit $2"
      answer="$1" answer_rc="$2"
      When call expose_sql_listener_for_primary_role test fenced-promotion
      The status should equal 1
      The variable read_only should equal ON
      The contents of file "$trace" should include open
      The contents of file "$trace" should not include unlock
      The contents of file "$trace" should include resume
      The file "$listener" should be exist
      The path "$writable" should not be exist
    End
  End

  It "closes read_only again if local root cannot be unlocked"
    unlock_local_root_writes() { return 1; }
    When call set_primary_read_write test require-dcs-lease-rebind
    The status should equal 1
    The variable read_only should equal ON
    The contents of file "$trace" should include lock-remote
    The contents of file "$DATA_DIR/watchdog" should include "primary-read-write local-root-unlock rc=1"
  End

  It "relocks both accounts on lease loss after remote unlock"
    unlock_remote_root_writes() { answer=secondary; }
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should equal 1
    The variable read_only should equal ON
    The contents of file "$trace" should include lock-local
    The contents of file "$trace" should not include write-probe
    The contents of file "$trace" should include resume
  End

  Context "syncer control port is not listening"
    Parameters
      false
      true
    End
    It "allows first-lease bootstrap to rebind with HAS_EXISTING_DATA=$1"
      HAS_EXISTING_DATA="$1" POD_INDEX=0 pause_rc=255 dcs_rc=1
      When call expose_sql_listener_for_primary_role default-pod0-primary
      The status should be success
      The contents of file "$trace" should include pause
      The contents of file "$trace" should include "start 0.0.0.0"
      The contents of file "$trace" should include resume-ready
      The file "$writable" should be exist
    End

    It "refuses a fenced promotion after a failed pause with HAS_EXISTING_DATA=$1"
      HAS_EXISTING_DATA="$1" POD_INDEX=0 pause_rc=255 dcs_rc=1
      When call expose_sql_listener_for_primary_role test fenced-promotion
      The status should equal 1
      The contents of file "$trace" should not include stop
      The file "$pending" should be exist
      The path "$writable" should not be exist
    End
  End

  It "rejects a refused pause if the leader ConfigMap appeared during bootstrap"
    POD_INDEX=0 pause_rc=255
    When call expose_sql_listener_for_primary_role default-pod0-primary
    The status should equal 1
    The contents of file "$trace" should not include stop
    The path "$writable" should not be exist
  End

  It "fences both accounts if the internal write probe fails"
    primary_internal_root_write_ready() { return 1; }
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should equal 1
    The variable read_only should equal ON
    The contents of file "$trace" should include lock-local
    The contents of file "$trace" should include lock-remote
    The path "$writable" should not be exist
  End

  It "does not ignore an explicit pause rejection during cold startup"
    HAS_EXISTING_DATA=false POD_INDEX=0 pause_rc=255 dcs_rc=1 pause_error="pause rejected"
    When call expose_sql_listener_for_primary_role default-pod0-primary
    The status should equal 1
    The contents of file "$trace" should not include stop
    The path "$writable" should not be exist
  End

  failed_restart() { ( expose_sql_listener_for_primary_role test fenced-promotion ); }
  It "resumes before waiting on a failed local restart"
    wait_for_mariadb_local() { return 1; }
    When call failed_restart
    The status should equal 1
    The contents of file "$trace" should include "resume
wait"
    The path "$pending" should not be exist
  End

  It "resumes without publishing when semisync setup fails"
    ensure_semisync_primary_role() { return 1; }
    When call expose_sql_listener_for_primary_role test fenced-promotion
    The status should equal 1
    The contents of file "$trace" should include resume
    The path "$writable" should not be exist
  End

  probe_after_promotion() {
    touch "$DATA_DIR/master.info" "$DATA_DIR/.replication-divergence-pending" "$DATA_DIR/.replication-pending"
    ( hold_divergence_until_promoted_or_exit test ) > "$DATA_DIR/result" || return 1
    cat > "$DATA_DIR/mariadb" <<'EOF'
#!/bin/sh
case "$*" in
  *bind_address*) printf 'bind_address\t0.0.0.0\n' ;;
  *"SELECT UPPER(CAST(@@global.read_only"*) echo OFF ;;
  *"SELECT 1"*|*"GRANT "*) exit 0 ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$DATA_DIR/mariadb"
    PATH="$DATA_DIR:$PATH" MARIADB_DATADIR="$DATA_DIR" MARIADB_ROLEPROBE_REQUIRE_SQL_LISTENER_READY=true \
      MARIADB_ROLEPROBE_SKIP_DB_READY=false /bin/sh "${entry%/*}/replication-roleprobe.sh"
  }
  It "publishes primary through the real role probe after a quarantined replica is promoted"
    When call probe_after_promotion
    The status should be success
    The output should equal primary
    The file "$writable" should be exist
    The file "$DATA_DIR/.replication-ready" should be exist
    The path "$DATA_DIR/.replication-divergence-pending" should not be exist
    The path "$DATA_DIR/.replication-pending" should not be exist
    The path "$DATA_DIR/master.info" should not be exist
  End
End
