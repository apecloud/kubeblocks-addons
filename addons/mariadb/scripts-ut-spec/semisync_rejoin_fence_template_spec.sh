# shellcheck shell=bash
# Static contracts and isolated behavior checks for replication startup and rejoin.

Describe "cmpd-replication.yaml rejoin fence template"
  template_file() {
    printf "%s/addons/mariadb/scripts/replication-entrypoint.sh" "${SHELLSPEC_CWD:?}"
  }

  prestop_file() {
    printf "%s/addons/mariadb/scripts/replication-prestop.sh" "${SHELLSPEC_CWD:?}"
  }

  template_contains() {
    grep -F "$1" "$(template_file)"
  }

  function_contains() {
    function_name="$1"
    expected="$2"
    awk -v function_name="${function_name}" -v expected="${expected}" '
      $0 ~ "^[[:space:]]*" function_name "\\(\\) \\{" { inside = 1 }
      inside && index($0, expected) > 0 { found = 1 }
      inside && /^[[:space:]]*}/ { exit }
      END { exit(found ? 0 : 1) }
    ' "$(template_file)"
  }

  wait_loop_queries_primary_before_reconcile() {
    primary_query_line="$(grep -n 'PRIMARY_SID=$(timeout 10 mariadb' "$(template_file)" | tail -1 | cut -d: -f1)"
    reconcile_line="$(grep -n 'reconcile_sql_listener_for_syncer_primary_once || true' "$(template_file)" | tail -1 | cut -d: -f1)"
    [ -n "${primary_query_line}" ] && [ -n "${reconcile_line}" ] || return 1
    [ "${primary_query_line}" -lt "${reconcile_line}" ]
  }

  runtime_secondary_follow_starts_io_before_health_cleanup() {
    begin_line="$(grep -n 'runtime-secondary-follow-configure-begin' "$(template_file)" | head -1 | cut -d: -f1)"
    io_line="$(awk -v begin="${begin_line}" 'NR > begin && index($0, "START SLAVE IO_THREAD;") { print NR; exit }' "$(template_file)")"
    cleanup_line="$(awk -v begin="${begin_line}" 'NR > begin && index($0, "prepare_fresh_replica_for_sql_thread_start") { print NR; exit }' "$(template_file)")"
    [ -n "${begin_line}" ] && [ -n "${io_line}" ] && [ -n "${cleanup_line}" ] || return 1
    [ "${begin_line}" -lt "${io_line}" ] && [ "${io_line}" -lt "${cleanup_line}" ]
  }

  publish_rejoin_accepts_syncer_primary_before_defensive_fail_closed() {
    before_line="$(grep -n 'replica-rejoin-before-expose-${label}' "$(template_file)" | head -1 | cut -d: -f1)"
    after_line="$(grep -n 'replica-rejoin-after-expose-${label}' "$(template_file)" | head -1 | cut -d: -f1)"
    fail_closed_line="$(grep -n 'after-expose-not-healthy' "$(template_file)" | head -1 | cut -d: -f1)"
    [ -n "${before_line}" ] && [ -n "${after_line}" ] && [ -n "${fail_closed_line}" ] || return 1
    [ "${before_line}" -lt "${fail_closed_line}" ] && [ "${after_line}" -lt "${fail_closed_line}" ]
  }

  existing_slave_loop_recovers_empty_runtime_slave_status() {
    recover_line="$(grep -n 'recover_empty_existing_slave_config_once "existing-slave-config"' "$(template_file)" | tail -1 | cut -d: -f1)"
    retry_line="$(grep -n 'Existing slave config is not healthy yet' "$(template_file)" | tail -1 | cut -d: -f1)"
    [ -n "${recover_line}" ] && [ -n "${retry_line}" ] || return 1
    [ "${recover_line}" -lt "${retry_line}" ]
  }

  replica_publish_recovers_semisync_slave_before_ready_marker() {
    recover_line="$(grep -n 'recover_semisync_slave_health_after_rejoin' "$(template_file)" | tail -2 | head -1 | cut -d: -f1)"
    ready_line="$(awk -v recover="${recover_line}" 'NR > recover && index($0, "mark_replication_ready") { print NR; exit }' "$(template_file)")"
    [ -n "${recover_line}" ] && [ -n "${ready_line}" ] || return 1
    [ "${recover_line}" -lt "${ready_line}" ]
  }

  replica_lock_checks_syncer_primary_around_read_only() {
    awk '
      index($0, "set_replica_read_only() {") { fn = 1 }
      fn && index($0, "before-lock") { before = NR }
      fn && index($0, "set_fail_closed_read_only \"${label}\"") { readonly = NR }
      fn && index($0, "after-read-only") { after = NR }
      fn && index($0, "set-replica-read-only label=${label}") { exit(before && readonly && after && before < readonly && readonly < after ? 0 : 1) }
      END { exit(before && readonly && after && before < readonly && readonly < after ? 0 : 1) }
    ' "$(template_file)"
  }

  publish_rejoin_accepts_syncer_primary_during_lock() {
    awk '
      index($0, "publish_replica_after_rejoin_ready() {") { fn = 1 }
      fn && index($0, "replica-rejoin-before-expose-lock-${label}") { before_lock = NR }
      fn && index($0, "replica-rejoin-after-expose-lock-${label}") { after_lock = NR }
      fn && index($0, "recover_semisync_slave_health_after_rejoin") { recover = NR; exit }
      END { exit(before_lock && after_lock && recover && before_lock < recover && after_lock < recover ? 0 : 1) }
    ' "$(template_file)"
  }

  runtime_secondary_reconcile_accepts_syncer_primary_during_lock() {
    awk '
      index($0, "reconcile_sql_listener_for_syncer_secondary_once() {") { fn = 1 }
      fn && index($0, "set_replica_read_only \"runtime-secondary-reconcile\"") { lock = NR }
      fn && index($0, "runtime-secondary-reconcile-lock") { accept = NR }
      fn && index($0, "runtime-secondary-listener-reconcile-ready") { ready = NR; exit }
      END { exit(lock && accept && ready && lock < accept && accept < ready ? 0 : 1) }
    ' "$(template_file)"
  }

  runtime_secondary_reconcile_publishes_healthy_slave_through_listener_gate() {
    awk '
      index($0, "reconcile_sql_listener_for_syncer_secondary_once() {") { fn = 1 }
      fn && index($0, "slave_status_is_healthy") { healthy = NR }
      fn && index($0, "publish_replica_after_rejoin_ready \"runtime-secondary-reconcile\"") { publish = NR }
      fn && index($0, "runtime-secondary-listener-reconcile-ready") { ready = NR }
      fn && index($0, "runtime-secondary-listener-reconcile-pending-after-publish") { pending = NR; exit }
      END { exit(healthy && publish && ready && pending && healthy < publish && publish < ready && ready < pending ? 0 : 1) }
    ' "$(template_file)"
  }

  secondary_expose_fast_path_requires_real_wildcard_listener() {
    awk '
      index($0, "expose_sql_listener_for_safe_role() {") { fn = 1 }
      fn && index($0, ".sql-listener-ready") && index($0, "mariadbd_listen_on_all_interfaces") { found = 1 }
      fn && index($0, "sql-listener-expose-stale-marker") { stale = 1 }
      fn && index($0, "sql-listener-expose-begin") { exit(found && stale ? 0 : 1) }
      END { exit(found && stale ? 0 : 1) }
    ' "$(template_file)"
  }

  It "declares an internal local admin before fencing user-facing root"
    When call template_contains 'MARIADB_INTERNAL_ROOT_USER="${MARIADB_INTERNAL_ROOT_USER:-kb_internal_root}"'
    The status should be success
    The output should include "MARIADB_INTERNAL_ROOT_USER"
  End

  It "waits for internal admin readiness before startup role decision"
    When call template_contains 'wait_for_internal_local_admin "startup-before-role-decision"'
    The status should be success
    The output should include "startup-before-role-decision"
  End

  It "does not ignore startup internal admin setup failure"
    When call template_contains 'ensure_internal_local_admin "startup-before-role-decision" || true'
    The status should be failure
  End

  It "selects internal admin only after a successful probe"
    When call function_contains "wait_for_internal_local_admin" "probe_internal_local_admin"
    The status should be success
  End

  It "grants internal admin the semisync promote dynamic privilege"
    When call function_contains "grant_internal_admin_runtime_privileges" "REPLICATION SLAVE ADMIN"
    The status should be success
  End

  It "requires internal admin promote privilege before role publishing"
    When call function_contains "wait_for_internal_local_admin" "internal_local_admin_has_required_privileges"
    The status should be success
  End

  It "clears stale preStop fence markers only on the first startup attempt in a container lifecycle"
    When call template_contains 'LIFECYCLE_MARKER="/tmp/.mariadb-startup-lifecycle"'
    The status should be success
    The output should include "/tmp/.mariadb-startup-lifecycle"
  End

  It "logs startup-time cleanup of stale PVC preStop markers"
    When call template_contains "clear-stale-prestop-fence-on-container-start"
    The status should be success
    The output should include "clear-stale-prestop-fence-on-container-start"
  End

  It "keeps the preStop fence on later startup attempts in the same container lifecycle"
    When call template_contains 'elif [ -f "${DATA_DIR}/.prestop-fence-started" ]; then'
    The status should be success
    The output should include ".prestop-fence-started"
  End

  It "logs refusal when preStop fence appears after the lifecycle marker exists"
    When call template_contains "decision=refuse-restart-after-prestop"
    The status should be success
    The output should include "refuse-restart-after-prestop"
  End

  It "requires internal admin primary semisync dynamic privilege before role publishing"
    When call function_contains "internal_local_admin_has_required_privileges" "REPLICATION_MASTER_ADMIN"
    The status should be success
  End

  It "requires internal admin read-only dynamic privilege before role publishing"
    When call function_contains "internal_local_admin_has_required_privileges" "READ_ONLY_ADMIN"
    The status should be success
  End

  It "keeps role publishing pending while internal admin is unavailable"
    When call function_contains "wait_for_internal_local_admin" "mark_replication_pending"
    The status should be success
  End

  It "defines the local root state helper"
    When call template_contains "set_local_root_account_state()"
    The status should be success
    The output should include "set_local_root_account_state"
  End

  It "defines the local root lock helper"
    When call template_contains "lock_local_root_writes()"
    The status should be success
    The output should include "lock_local_root_writes"
  End

  It "defines the local root unlock helper"
    When call template_contains "unlock_local_root_writes()"
    The status should be success
    The output should include "unlock_local_root_writes"
  End

  It "locks local root using the local secondary grant body"
    When call function_contains "set_local_root_account_state" "GRANT \${CMPD_SECONDARY_FENCE_GRANT_BODY_LOCAL} ON *.* TO '\${user}'@'\${host}';"
    The status should be success
  End

  It "alpha.64 v1: secondary fence grant body constant explicitly excludes SUPER (alpha.81 v1: insert SLAVE MONITOR between REPLICATION CLIENT and REPLICATION MASTER ADMIN for MariaDB 11.4 SHOW SLAVE STATUS support)"
    When call template_contains 'CMPD_SECONDARY_FENCE_GRANT_BODY="SELECT, PROCESS, RELOAD, REPLICATION SLAVE, REPLICATION CLIENT, SLAVE MONITOR, REPLICATION MASTER ADMIN"'
    The status should be success
    The output should include "CMPD_SECONDARY_FENCE_GRANT_BODY"
  End

  It "keeps syncer local root semisync dynamic privileges while table writes are fenced"
    When call function_contains "grant_optional_local_root_privileges" "REPLICATION MASTER ADMIN"
    The status should be success
  End

  It "locks local root after putting a replica into read-only"
    When call function_contains "set_replica_read_only" "lock_local_root_writes \"\${label}\""
    The status should be success
  End

  It "clears stale primary readiness before publishing a replica"
    When call function_contains "set_replica_read_only" ".primary-read-write-ready"
    The status should be success
  End

  It "unlocks local root before publishing a primary as writable"
    When call function_contains "set_primary_read_write" "unlock_local_root_writes \"\${label}\""
    The status should be success
  End

  It "does not probe local root table writes before publishing a primary as writable"
    When call function_contains "set_primary_read_write" "primary_local_root_write_ready"
    The status should be failure
  End

  It "does not call syncer's removed write-check command"
    writecheck_pattern='syncer'"ctl.*write"'check'
    scripts_dir="$(template_file)"
    scripts_dir="${scripts_dir%/*}"
    When call grep -R -E "${writecheck_pattern}" "${scripts_dir}"
    The status should equal 1
  End

  It "probes internal root table writes before publishing a primary as writable"
    When call function_contains "set_primary_read_write" "primary_internal_root_write_ready"
    The status should be success
  End

  It "requires local root unlock before publishing a primary as writable"
    When call function_contains "set_primary_read_write" "primary-read-write local-root-unlock rc=1"
    The status should be success
  End

  It "rejects a primary when remote root reconciliation fails"
    When call function_contains "set_primary_read_write" 'fail_primary_read_write_gate "${label}" "remote-root-ensure"'
    The status should be success
  End

  It "records failed primary write gates before publishing a primary as writable"
    When call function_contains "fail_primary_read_write_gate" "primary-read-write \${reason} rc=1"
    The status should be success
  End

  It "requires the remote root check before opening primary writes"
    When call function_contains "set_primary_read_write" 'if ! ensure_remote_root_account "${label}"; then'
    The status should be success
  End

  It "fails closed when read_only cannot be opened for a primary"
    When call function_contains "set_primary_read_write" "fail_primary_read_write_gate \"\${label}\" \"read-only-open\""
    The status should be success
  End

  It "marks primary read-write readiness after local root and read_only are fixed"
    When call function_contains "set_primary_read_write" ".primary-read-write-ready"
    The status should be success
  End

  It "only references the obsolete fence marker for startup cleanup"
    When call grep -F '.remote-root-fence-role' "$(template_file)"
    The status should be success
    The lines of output should equal 1
    The output should include '${DATA_DIR}/.remote-root-fence-role'
  End

  It "clears primary read-write readiness when replication becomes pending"
    When call function_contains "mark_replication_pending" ".primary-read-write-ready"
    The status should be success
  End

  It "does not dynamically lock or unlock remote root"
    When call grep -E 'lock_remote_root_writes|set_remote_root_account_state|\.mariadb-root-host' "$(template_file)"
    The status should equal 1
    The output should equal ""
  End

  It "keeps unresolved startup locally fenced"
    When call template_contains "lock_local_root_writes \"startup-before-role-decision\""
    The status should be success
    The output should include "startup-before-role-decision"
  End

  It "pre-locks local root before remote-root startup fencing"
    When call template_contains "lock_local_root_writes \"startup-before-role-decision-pre-remote\""
    The status should be success
    The output should include "startup-before-role-decision-pre-remote"
  End

  It "does not unlock local root as a remote-root helper side effect"
    When call template_contains "ensure_local_root_accounts"
    The status should be failure
  End

  It "locks local root persistently in preStop"
    When call grep -F "lock_local_root_for_prestop \"prestop\" \"socket\"" "$(prestop_file)"
    The status should be success
    The output should include "lock_local_root_for_prestop"
  End

  It "keeps unresolved wait-loop roles locally fenced"
    When call template_contains "lock_local_root_writes \"wait-primary-loop-entry\""
    The status should be success
    The output should include "wait-primary-loop-entry"
  End

  It "queries the Primary Service before accepting syncer primary in the wait loop"
    When call wait_loop_queries_primary_before_reconcile
    The status should be success
  End

  It "defers fresh non-pod0 syncer primary promotion during bootstrap grace"
    When call template_contains "runtime-primary-listener-reconcile-defer reason=fresh-bootstrap-grace"
    The status should be success
    The output should include "fresh-bootstrap-grace"
  End

  # [REMOVED] Test for "primary-service-routes-to-peer" — this pattern was
  # removed during CMPD consolidation (PR #2933).

  It "repairs a syncer primary whose SQL listener is exposed before local write access is ready"
    When call function_contains "reconcile_sql_listener_for_syncer_primary_once" "primary-role-state-drift"
    The status should be success
  End

  It "exposes syncer-promoted primary only after primary local write access is ready"
    When call function_contains "reconcile_sql_listener_for_syncer_primary_once" "expose_sql_listener_for_primary_role \"syncer-promoted-primary\""
    The status should be success
  End

  It "marks an already exposed syncer primary pending if local writes are not ready"
    When call function_contains "expose_sql_listener_for_primary_role" "existing-listener-local-write-not-ready"
    The status should be success
  End

  It "resets stale slave config when an already exposed listener becomes primary"
    When call function_contains "expose_sql_listener_for_primary_role" "STOP SLAVE; RESET SLAVE ALL"
    The status should be success
  End

  It "reconciles already exposed syncer primary when stale slave files remain"
    When call function_contains "reconcile_sql_listener_for_syncer_primary_once" "master.info"
    The status should be success
  End

  It "lets an existing slave config accept syncer primary promotion before retrying replica recovery"
    When call template_contains "Existing slave config accepted syncer primary promotion"
    The status should be success
    The output should include "Existing slave config accepted syncer primary promotion"
  End

  It "accepts syncer primary promotion inside replica rejoin before fail-closing as replica"
    When call publish_rejoin_accepts_syncer_primary_before_defensive_fail_closed
    The status should be success
  End

  It "defines semisync slave health recovery after replication rejoin"
    When call template_contains "recover_semisync_slave_health_after_rejoin()"
    The status should be success
    The output should include "recover_semisync_slave_health_after_rejoin"
  End

  It "restarts the slave IO thread when semisync slave status stays OFF"
    When call template_contains "STOP SLAVE IO_THREAD; START SLAVE IO_THREAD;"
    The status should be success
    The output should include "START SLAVE IO_THREAD"
  End

  It "recovers semisync slave health before publishing replica rejoin readiness"
    When call replica_publish_recovers_semisync_slave_before_ready_marker
    The status should be success
  End

  It "checks syncer primary before and after fail-closed read_only in replica lock"
    When call replica_lock_checks_syncer_primary_around_read_only
    The status should be success
  End

  It "accepts syncer primary promotion while publish path is inside replica lock"
    When call publish_rejoin_accepts_syncer_primary_during_lock
    The status should be success
  End

  It "accepts syncer primary promotion while runtime secondary reconcile is inside replica lock"
    When call runtime_secondary_reconcile_accepts_syncer_primary_during_lock
    The status should be success
  End

  It "publishes a healthy runtime secondary through the SQL listener gate"
    When call runtime_secondary_reconcile_publishes_healthy_slave_through_listener_gate
    The status should be success
  End

  It "does not trust .sql-listener-ready without a real wildcard listener in syncer-secondary expose path"
    When call secondary_expose_fast_path_requires_real_wildcard_listener
    The status should be success
  End

  It "logs replica rejoin handoff to syncer primary publication"
    When call template_contains "action=accept-primary-promotion"
    The status should be success
    The output should include "accept-primary-promotion"
  End

  It "keeps pod-0 blocked self-election in a reconcile loop instead of exiting permanently"
    When call template_contains "pod-0 startup: blocked self-election, awaiting syncer promotion or primary Service"
    The status should be success
    The output should include "blocked self-election"
  End

  It "lets pod-0 accept syncer primary promotion after blocked self-election"
    When call template_contains "pod-0 accepted syncer primary promotion after blocked self-election"
    The status should be success
    The output should include "accepted syncer primary promotion"
  End

  It "reconciles syncer secondary into fail-closed local SQL state"
    When call function_contains "reconcile_sql_listener_for_syncer_secondary_once" "set_replica_read_only"
    The status should be success
  End

  It "keeps syncer secondary unpublished until replication is healthy"
    When call function_contains "reconcile_sql_listener_for_syncer_secondary_once" "mark_replication_pending"
    The status should be success
  End

  It "lets syncer secondary actively configure replication to the Primary Service"
    When call template_contains "runtime-secondary-follow-configure-begin"
    The status should be success
    The output should include "runtime-secondary-follow-configure-begin"
  End

  It "defines an existing-slave runtime-status recovery helper"
    When call function_contains "recover_empty_existing_slave_config_once" "empty-runtime-slave-status"
    The status should be success
  End

  It "reconfigures existing slave config when runtime slave status disappears"
    When call existing_slave_loop_recovers_empty_runtime_slave_status
    The status should be success
  End

  It "starts runtime secondary IO before local health cleanup"
    When call runtime_secondary_follow_starts_io_before_health_cleanup
    The status should be success
  End

  It "publishes syncer secondary only after runtime follow becomes healthy"
    When call template_contains "runtime-secondary-listener-reconcile-ready-after-configure"
    The status should be success
    The output should include "runtime-secondary-listener-reconcile-ready-after-configure"
  End

  It "keeps runtime secondary follow blocked on user-table GTID divergence"
    When call template_contains "runtime-secondary-follow-configure-blocked label=\${label} reason=gtid-divergence"
    The status should be success
    The output should include "runtime-secondary-follow-configure-blocked"
  End

  It "runs secondary reconciliation in the runtime wait loop"
    When call function_contains "wait_for_mariadbd_with_role_reconcile" "reconcile_sql_listener_for_syncer_secondary_once"
    The status should be success
  End

  It "keeps no-primary paths locally fenced"
    When call function_contains "block_existing_datadir_self_election_without_primary" "lock_local_root_writes \"no-primary-existing-datadir\""
    The status should be success
  End

  It "keeps GTID divergence paths locally fenced"
    When call function_contains "fail_closed_for_gtid_divergence" "lock_local_root_writes \"gtid-divergence\""
    The status should be success
  End

  # [REMOVED] Test for clear_local_kb_health_check_table — this function was
  # removed during CMPD consolidation (PR #2933).

  It "starts fresh replica IO before local health cleanup"
    When call template_contains "START SLAVE IO_THREAD;"
    The status should be success
    The output should include "START SLAVE IO_THREAD"
  End

  It "starts fresh replica SQL after local health cleanup"
    When call template_contains "START SLAVE SQL_THREAD;"
    The status should be success
    The output should include "START SLAVE SQL_THREAD"
  End

  # [REMOVED] Tests for repair_kb_health_check_replication_error,
  # with_local_read_write_for_health_check_repair,
  # slave_status_has_kb_health_check_repairable_error, and
  # "fresh-health-check-cleanup-failed" — these functions/patterns were
  # removed during CMPD consolidation (PR #2933).

  It "uses the internal admin for preStop SQL so root can stay fenced"
    When call grep -F "mariadb -u\"\${INTERNAL_ROOT_USER}\" -p\"\${MARIADB_ROOT_PASSWORD}\"" "$(prestop_file)"
    The status should be success
    The output should include "INTERNAL_ROOT_USER"
  End

  Describe "replication entrypoint gates"
    # Load named functions only. Sourcing the entrypoint would bootstrap a server.
    load_entrypoint() {
      eval "$(awk -v names=" $* " '
        /^(CMPD_EXPLICIT_PRIMARY_GRANT_BODY|EXTRA_ROOT_BYPASS_PRIVILEGES)=/ { print }
        /^[a-z0-9_]+\(\) \{$/ {
          name = $1
          sub(/\(\)$/, "", name)
          active = index(names, " " name " ")
        }
        active { print }
        /^}/ { active = 0 }
      ' "$(template_file)")"
    }
    setup_gate() {
      DATA_DIR=$(mktemp -d)
      mkdir -p "$DATA_DIR/log" "$DATA_DIR/tmp"
      MARIADB_ROOT_USER=root
      MARIADB_INTERNAL_ROOT_USER=kb_internal_root
      MARIADB_ROOT_PASSWORD=""
      MARIADB_ROOT_HOST="10.244.%"
      SERVICE_ID=1
      PRIMARY_HOST=primary
    }
    cleanup_gate() { rm -rf "${DATA_DIR:?}"; }
    BeforeEach "setup_gate"
    AfterEach "cleanup_gate"
    prestop_watchdog_log() { :; }

    Context "external root reconciliation"
      setup_grants() {
        load_entrypoint sql_quote bypass_revoke_list_from_grants extra_root_bypass_revoke_list \
          query_root_role_pairs clear_unreachable_root_default_roles revoke_all_root_bypass_roles \
          revoke_extra_remote_root_bypass_privileges ensure_remote_root_account
        INTERNAL_LOCAL=(grant_sql)
        calls="$DATA_DIR/sql"
      }
      BeforeEach "setup_grants"
      read_only_value() { echo NO_LOCK_NO_ADMIN; }
      grant_optional_remote_root_privileges() { echo monitor >> "$calls"; }
      grant_sql() {
        printf '%s\n' "$*" >> "$calls"
        case "$*" in
          *"WITH RECURSIVE remaining_roles"*"JOIN mysql.user"*"is_role = 'N'"*"rr.role_name IS NULL"*)
            if [ "${orphan:-no}" = yes ]; then echo '@%'; fi ;;
          *"WITH RECURSIVE granted_roles"*"JOIN mysql.user"*"is_role = 'N'"*"JOIN granted_roles"*)
            [ "${role_error:-}" != query ] || return 1
            if [ "${roles:-no}" = yes ]; then
              printf '@10.244.%%\t@safe_reader\t@safe_reader\n'
              if ! grep -q 'DELETE FROM mysql.roles_mapping' "$calls" || [ "${role_error:-}" = residual ]; then
                printf '@%%\t@outer_dba\t@%s\n' outer_dba risky_a risky_b
              fi
            fi ;;
          *"SELECT CONCAT('@', Host)"*"is_role = 'N'"*"NOT IN"*)
            if [ "${legacy:-no}" != no ]; then echo '@%'; fi ;;
          *"SHOW GRANTS FOR 'root'@'%'"*)
            if grep -q 'REVOKE SUPER' "$calls" && [ "${legacy:-}" != residual ]; then
              echo "GRANT USAGE ON *.* TO 'root'@'%'"
            else
              echo "GRANT ALL PRIVILEGES ON *.* TO 'root'@'%'"
            fi ;;
          *"SHOW GRANTS FOR 'root'@'10.244.%'"*)
            echo "GRANT ${configured:-SELECT} ON *.* TO 'root'@'10.244.%'"
            echo "GRANT ALL PRIVILEGES ON app_db.* TO 'root'@'10.244.%'" ;;
          *"SHOW GRANTS FOR 'risky_"*) echo "GRANT READ ONLY ADMIN ON *.* TO 'risky'" ;;
          *"SHOW GRANTS FOR '"*) echo "GRANT USAGE ON *.* TO 'role'" ;;
          *"DELETE FROM mysql.roles_mapping"*) [ "${role_error:-}" != delete ] ;;
          *"SET DEFAULT ROLE NONE"*) [ "${role_error:-}" != default ] ;;
          *"SET GLOBAL read_only"*|*"SET SESSION sql_log_bin=0"*) return 0 ;;
          *) return 1 ;;
        esac
      }

      It "resets only global privileges and restores strict read_only"
        When call ensure_remote_root_account startup
        The status should be success
        The contents of file "$calls" should include "GRANT SELECT ON *.* TO 'root'@'10.244.%';"
        The contents of file "$calls" should include "REVOKE ALL PRIVILEGES ON *.* FROM 'root'@'10.244.%';"
        The contents of file "$calls" should include "ON *.* TO 'root'@'10.244.%' WITH GRANT OPTION"
        The contents of file "$calls" should not include "REVOKE ALL PRIVILEGES, GRANT OPTION"
        The contents of file "$calls" should not include "CREATE USER IF NOT EXISTS 'root'@'%'"
        The contents of file "$calls" should include "SET GLOBAL read_only = NO_LOCK_NO_ADMIN"
      End

      It "skips local host creation but still checks the other accounts and roles"
        MARIADB_ROOT_HOST=localhost
        When call ensure_remote_root_account
        The status should be success
        The contents of file "$calls" should not include "CREATE USER"
        The contents of file "$calls" should include "WITH RECURSIVE remaining_roles"
        The contents of file "$calls" should include "NOT IN ('localhost', '127.0.0.1', '::1', 'localhost')"
      End

      It "restores strict read_only even when the configured account still has SUPER"
        configured=SUPER
        When call ensure_remote_root_account
        The status should equal 1
        The contents of file "$calls" should include "SET GLOBAL read_only = ON"
        The contents of file "$calls" should include "SET GLOBAL read_only = NO_LOCK_NO_ADMIN"
      End

      It "removes only the six global bypass privileges from a legacy wildcard account"
        legacy=yes
        When call revoke_extra_remote_root_bypass_privileges
        The status should be success
        The contents of file "$calls" should include "REVOKE SUPER, READ_ONLY ADMIN, SET USER, BINLOG ADMIN, REPLICATION SLAVE ADMIN, CONNECTION ADMIN ON *.* FROM 'root'@'%'"
        The contents of file "$calls" should not include "DROP USER"
      End

      It "blocks publication when a wildcard account retains bypass privileges"
        legacy=residual
        When call ensure_remote_root_account
        The status should equal 1
      End

      It "normalizes direct privilege names and ignores database-level grants"
        When call bypass_revoke_list_from_grants "GRANT SELECT, READ ONLY ADMIN, SET USER ON *.* TO root
GRANT ALL PRIVILEGES ON app_db.* TO root"
        The status should be success
        The output should equal "READ_ONLY ADMIN, SET USER"
      End

      It "rejects unreadable global privileges"
        When call bypass_revoke_list_from_grants "GRANT ALL PRIVILEGES ON app_db.* TO root"
        The status should equal 1
      End

      detach_and_count() {
        revoke_all_root_bypass_roles || return 1
        grep -c 'DELETE FROM mysql.roles_mapping' "$calls"
      }
      It "detaches a shared DBA role once across nested branches and retains the safe default"
        roles=yes
        When call detach_and_count
        The status should be success
        The output should equal 1
        The contents of file "$calls" should include "WHERE User = 'root' AND Host = '%' AND Role = 'outer_dba'"
        The contents of file "$calls" should not include "Role = 'safe_reader'"
        The contents of file "$calls" should not include "SET DEFAULT ROLE NONE"
      End

      Context "unreachable default roles"
        Parameters
          "no"
          "yes"
        End
        It "clears an unreachable default including after an interrupted detach (roles=$1)"
          roles="$1" orphan=yes
          When call revoke_all_root_bypass_roles
          The status should be success
          The contents of file "$calls" should include "SET DEFAULT ROLE NONE FOR 'root'@'%'"
        End
      End

      Context "failed role reconciliation"
        Parameters
          "query"
          "delete"
          "default"
          "residual"
        End
        It "fails closed on a role $1 error"
          roles=yes orphan=yes role_error="$1"
          When call ensure_remote_root_account
          The status should equal 1
          The contents of file "$calls" should include "SET GLOBAL read_only = NO_LOCK_NO_ADMIN"
        End
      End
    End

    Context "GTID catch-up, replica publication and promotion"
      setup_rejoin() {
        load_entrypoint query_primary_gtid_binlog_pos gtid_state_is_covered_by wait_for_gtid_caught_up_with_primary \
          mark_replication_ready mark_replication_pending publish_replica_after_rejoin_ready \
          accept_syncer_primary_promotion_from_replica_path expose_sql_listener_for_primary_role \
          set_primary_read_write fail_primary_read_write_gate reconcile_sql_listener_for_syncer_secondary_once \
          set_replica_read_only replica_lock_abort_if_syncer_primary slave_status_is_healthy
        LOCAL=(local_command)
        trace=""
        ticks=0
        role_now=secondary
        position=0-2-10
      }
      BeforeEach "setup_rejoin"
      date() { echo "$ticks"; }
      sleep() {
        ticks=$((ticks+$1))
        trace="$trace wait"
        position=0-2-10
        if [ "${promote:-}" = yes ]; then role_now=primary; fi
      }
      timeout() {
        echo "$3" >> "$DATA_DIR/probes"
        case "$3" in
          -uroot) [ "${root_failure:-}" != yes ] || return 1; echo "${route:-2}|0-2-10" ;;
          -ukb_internal_root) echo "${internal_route:-2}|0-2-10" ;;
          *) return 1 ;;
        esac
      }
      local_command() {
        case "$2" in
          *gtid_current_pos*) echo "$position" ;;
          *gtid_binlog_state*) echo "${binlog_state:-}" ;;
          "STOP SLAVE; RESET SLAVE ALL;") trace="$trace stop-replication" ;;
          "SET GLOBAL read_only = 0;") trace="$trace open-writes" ;;
        esac
      }
      query_local_syncer_role() { echo "$role_now"; }
      query_slave_status_verbose() { echo "Slave_IO_Running: Yes Slave_SQL_Running: Yes Last_IO_Errno: 0 Last_SQL_Errno: 0"; }
      keep_replica_pending_until_healthy() { mark_replication_pending; }
      wait_for_replication_healthy() { :; }
      recover_semisync_slave_health_after_rejoin() { trace="$trace semisync"; }
      ensure_remote_root_account() {
        trace="$trace ensure-$1"
        [ "$1" != "${fail_at:-}" ]
      }
      mariadbd_listen_on_all_interfaces() { [ -f "$DATA_DIR/.sql-listener-ready" ]; }
      expose_sql_listener_for_safe_role() {
        if ! mariadbd_listen_on_all_interfaces; then trace="$trace expose"; fi
        touch "$DATA_DIR/.sql-listener-ready"
      }
      pod0_dcs_bootstrap_grace_active() { return 1; }
      read_only_is_fail_closed() { return 0; }
      set_fail_closed_read_only() { echo "$1" >> "$DATA_DIR/readonly"; }
      lock_local_root_writes() { echo "$1" >> "$DATA_DIR/locks"; }
      unlock_local_root_writes() { :; }
      ensure_semisync_replica_role() { :; }
      ensure_semisync_primary_role() { :; }
      reset_semisync_master_ack_receiver_if_enabled() { :; }
      primary_internal_root_write_ready() { :; }
      stop_mariadbd_process() { :; }
      start_mariadbd_process() { trace="$trace bind-$1"; }
      wait_for_mariadb_local() { :; }

      It "falls back to internal root when the remote root connection fails"
        root_failure=yes
        When call query_primary_gtid_binlog_pos
        The status should be success
        The output should equal "0-2-10"
        The contents of file "$DATA_DIR/probes" should include "-ukb_internal_root"
      End

      It "times out rather than accepting its own server_id as the target"
        route=1 internal_route=1
        When call wait_for_gtid_caught_up_with_primary self 0 1
        The status should equal 1
      End

      It "accepts a watermark covered by binlog state"
        position=0-3-5 binlog_state=0-2-11
        When call wait_for_gtid_caught_up_with_primary rejoin 0 1
        The status should be success
      End

      publish_and_count_targets() {
        publish_replica_after_rejoin_ready replica || return 1
        grep -c '^-uroot$' "$DATA_DIR/probes"
      }
      It "waits despite healthy threads, captures one target per gate and hardens before each publication"
        position=0-2-9
        When call publish_and_count_targets
        The status should be success
        The output should equal 2
        The variable trace should equal " wait ensure-replica-before-expose expose semisync ensure-replica-post-catch-up"
        The file "$DATA_DIR/.replication-ready" should be exist
        The path "$DATA_DIR/.replication-pending" should not be exist
      End

      It "keeps the listener closed if the first check fails"
        fail_at=replica-before-expose
        When call publish_replica_after_rejoin_ready replica
        The status should equal 1
        The file "$DATA_DIR/.replication-pending" should be exist
        The path "$DATA_DIR/.sql-listener-ready" should not be exist
      End

      It "only runs the second gate on an open listener and fences again if it fails"
        touch "$DATA_DIR/.sql-listener-ready" "$DATA_DIR/.replication-ready"
        fail_at=replica-post-catch-up
        When call publish_replica_after_rejoin_ready replica
        The status should equal 1
        The variable trace should equal " semisync ensure-replica-post-catch-up"
        The file "$DATA_DIR/.replication-pending" should be exist
        The path "$DATA_DIR/.replication-ready" should not be exist
        The contents of file "$DATA_DIR/locks" should include "replica-post-catch-up-failed"
        The contents of file "$DATA_DIR/readonly" should include "replica-post-catch-up-failed"
      End

      It "signals promotion to the replica caller with rc 2"
        role_now=primary
        When call wait_for_gtid_caught_up_with_primary rejoin 0 1
        The status should equal 2
        The path "$DATA_DIR/probes" should not be exist
      End

      It "stops replay and checks grants before exposing a replica promoted during catch-up"
        position=0-2-9 promote=yes
        When call publish_replica_after_rejoin_ready replica
        The status should be success
        The variable trace should include " wait stop-replication ensure-sql-listener-primary-syncer-primary-during-replica-rejoin-before-expose-catch-up-replica bind-0.0.0.0"
        The file "$DATA_DIR/.primary-read-write-ready" should be exist
        The file "$DATA_DIR/.replication-ready" should be exist
      End

      It "does not bind publicly when promotion hardening fails"
        fail_at=sql-listener-primary-promote
        When call expose_sql_listener_for_primary_role promote
        The status should equal 1
        The variable trace should equal " stop-replication ensure-sql-listener-primary-promote"
        The file "$DATA_DIR/.replication-pending" should be exist
      End

      It "blocks writes when hardening fails on an existing listener"
        touch "$DATA_DIR/.sql-listener-ready"
        fail_at=promote
        When call expose_sql_listener_for_primary_role promote
        The status should equal 1
        The variable trace should equal " stop-replication ensure-promote"
        The contents of file "$DATA_DIR/locks" should include "promote-remote-root-ensure"
        The path "$DATA_DIR/.primary-read-write-ready" should not be exist
      End

      It "does no lock or grant work on a healthy secondary"
        touch "$DATA_DIR/master.info"
        mark_replication_ready
        When call reconcile_sql_listener_for_syncer_secondary_once
        The status should be success
        The variable trace should equal ""
        The path "$DATA_DIR/locks" should not be exist
      End

      demote_then_promote() {
        reconcile_sql_listener_for_syncer_secondary_once || return 1
        [ ! -f "$DATA_DIR/.primary-read-write-ready" ] || return 1
        reconcile_sql_listener_for_syncer_secondary_once || return 1
        role_now=primary
        expose_sql_listener_for_primary_role promote
      }
      It "reconciles a demoted primary once and rechecks on its next promotion"
        touch "$DATA_DIR/master.info" "$DATA_DIR/.primary-read-write-ready"
        mark_replication_ready
        When call demote_then_promote
        The status should be success
        The variable trace should equal " semisync ensure-runtime-secondary-reconcile-post-catch-up stop-replication ensure-promote open-writes"
        The file "$DATA_DIR/.primary-read-write-ready" should be exist
      End
    End

    Context "restricted pod-0 startup"
      setup_pod0() {
        load_entrypoint query_syncer_dcs_leader_configmap_state probe_restricted_pod0_primary_service resolve_restricted_pod0_startup
        MARIADB_PID=$$
        PRIMARY_SID=""
        root_err="$DATA_DIR/tmp/.pod0-root-probe.err"
        touch "$root_err"
        dcs_rc=1
        dcs_message="Leader configmap is not found."
      }
      BeforeEach "setup_pod0"
      timeout() {
        case "$3" in
          dcs-leader-status) echo "$dcs_message" >&2; return "$dcs_rc" ;;
          -ukb_internal_root) echo "${internal_sid:-}" ;;
          -uroot) echo "${retry_sid:-}" ;;
          *) return 1 ;;
        esac
      }
      sleep() {
        [ "$1" = 3 ] || return 1
        dcs_rc=1
        retry_sid="${new_peer:-}"
      }

      Context "DCS response handling"
        Parameters
          0 "Leader is pod-1" "present"
          1 "Leader configmap exists but leader is empty." "present"
          1 "Leader configmap is not found." "absent"
          1 "API unavailable" "unknown"
          2 "Leader configmap is not found." "unknown"
          124 "" "unknown"
        End
        It "classifies dcs-leader-status rc=$1 '$2' as $3"
          dcs_rc="$1" dcs_message="$2"
          When call query_syncer_dcs_leader_configmap_state
          The status should be success
          The output should equal "$3"
        End
      End

      It "discovers a peer via internal root and removes both temporary errors"
        internal_sid=2
        When call resolve_restricted_pod0_startup "$root_err"
        The status should be success
        The variable PRIMARY_SID should equal 2
        The output should include "via internal admin"
        The path "$root_err" should not be exist
        The path "$DATA_DIR/tmp/.pod0-internal-probe.err" should not be exist
      End

      Context "service authentication errors"
        Parameters
          1044
          1045
          1130
          1227
          4151
        End
        It "keeps pod-0 read-only on ERROR $1 even with no leader ConfigMap"
          echo "ERROR $1 (HY000)" > "$root_err"
          When call resolve_restricted_pod0_startup "$root_err"
          The status should be success
          The variable PRIMARY_SID should equal "peer-auth-denied"
          The output should include "authentication error"
        End
      End

      It "excludes self-routing and waits for syncer when the ConfigMap exists"
        internal_sid="$SERVICE_ID" dcs_rc=0
        When call resolve_restricted_pod0_startup "$root_err"
        The status should be success
        The variable PRIMARY_SID should equal "await-syncer-or-peer"
        The output should include "awaiting syncer decision"
      End

      Context "transient DCS errors"
        Parameters
          "no peer" ""
          "peer" "2"
        End
        It "reprobes the service and DCS after a timeout with $1"
          dcs_rc=124 new_peer="$2"
          When call resolve_restricted_pod0_startup "$root_err"
          The status should be success
          The output should include "retrying in 3s"
          The variable PRIMARY_SID should equal "$2"
        End
      End

      It "aborts unresolved bootstrap on preStop"
        dcs_rc=124
        touch "$DATA_DIR/.prestop-fence-started"
        When call resolve_restricted_pod0_startup "$root_err"
        The status should equal 1
      End
    End
  End
End
