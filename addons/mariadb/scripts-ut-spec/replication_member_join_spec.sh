# shellcheck shell=sh
# Unit tests for replication-member-join.sh
# Tests primary detection guard, slave running check, and GTID alignment logic.
# The mariadb binary is mocked via local_sql/primary_sql function overrides.

Describe "replication-member-join.sh"
  setup() {
    TEST_DIR=$(mktemp -d)
    export MARIADB_DATADIR="$TEST_DIR"
    export DATA_DIR="$TEST_DIR"
    export CLUSTER_NAME="mdb"
    export COMPONENT_NAME="mariadb"
    export CLUSTER_NAMESPACE="demo"
    export MARIADB_ROOT_USER="root"
    export MARIADB_ROOT_PASSWORD="secret"
    export MARIADB_CLI="mariadb"
    export PRIMARY_HOST="mdb-mariadb.demo.svc.cluster.local"
    export PRIMARY_SAMPLE_SLEEP_SECONDS=0
    unset SYNCERCTL_BIN SYNCERCTL_PORT MARIADB_HEARTBEAT_GTID_DOMAIN
  }
  BeforeEach "setup"

  cleanup() {
    rm -rf "$TEST_DIR"
    unset MARIADB_DATADIR DATA_DIR PRIMARY_HOST
    unset MARIADB_CLI
    unset PRIMARY_SAMPLE_RETRIES PRIMARY_SAMPLE_SLEEP_SECONDS
    unset MYSQL_CLIENT_DIR
    unset CLUSTER_NAME COMPONENT_NAME CLUSTER_NAMESPACE
    unset MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD
  }
  AfterEach "cleanup"

  Include ../scripts/replication-member-join.sh

  Describe "is_self_primary()"
    Context "when primary service routes to this pod (same server_id)"
      It "returns success (we are the primary)"
        local_sql()   { echo "100"; }
        primary_sql() { echo "100"; }
        When call is_self_primary
        The status should be success
      End
    End

    Context "when primary service routes to a different pod"
      It "returns failure (we are not the primary)"
        local_sql()   { echo "101"; }
        primary_sql() { echo "100"; }
        When call is_self_primary
        The status should be failure
      End
    End

    Context "when primary_sql returns empty (primary unreachable)"
      It "returns failure (empty primary_sid → not self)"
        local_sql()   { echo "101"; }
        primary_sql() { echo ""; }
        When call is_self_primary
        The status should be failure
      End
    End
  End

  Describe "is_slave_running()"
    Context "when SHOW SLAVE STATUS returns empty (not configured)"
      It "returns failure (not configured)"
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "" ;;
          esac
        }
        When call is_slave_running
        The status should be failure
      End
    End

    Context "when slave is configured and IO thread is running"
      It "returns success"
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *"Slave_running"*)     echo "Slave_running	ON" ;;
          esac
        }
        When call is_slave_running
        The status should be success
      End
    End

    Context "when slave is configured but IO thread is stopped"
      It "returns failure (needs reconfiguration)"
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *"Slave_running"*)     echo "Slave_running	OFF" ;;
          esac
        }
        When call is_slave_running
        The status should be failure
      End
    End
  End

  Describe "sample_primary_for_divergence()"
    It "queries primary sample as tabular columns and stores parsed fields separately"
      PRIMARY_SAMPLE_RETRIES=1
      ACTIVE_PRIMARY_HOST="mdb-mariadb.demo.svc.cluster.local"
      host_sql() {
        case "$*" in
          *"SELECT @@server_id, @@hostname, @@global.read_only, CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*) ;;
          *) return 1 ;;
        esac
        printf '2\tmdb-mariadb-1\t0\t0-1-8550,0-2-8689\n'
      }
      When call sample_primary_for_divergence
      The status should be success
      The variable PRIMARY_SAMPLE_SERVER_ID should eq "2"
      The variable PRIMARY_SAMPLE_RESOLVED_ENDPOINT should eq "mdb-mariadb-1"
      The variable PRIMARY_SAMPLE_READ_ONLY should eq "0"
      The variable PRIMARY_SAMPLE_GTID should eq "0-1-8550,0-2-8689"
      The variable PRIMARY_SAMPLE_LOG should include "attempt=1 host=mdb-mariadb.demo.svc.cluster.local server_id=2 resolved_endpoint=mdb-mariadb-1 read_only=0 gtid=0-1-8550,0-2-8689"
    End

    It "accepts monotonic GTID advancement from the same primary identity"
      PRIMARY_SAMPLE_RETRIES=2
      ACTIVE_PRIMARY_HOST="mdb-mariadb.demo.svc.cluster.local"
      echo 0 > "${TEST_DIR}/sample-count"
      host_sql() {
        case "$*" in
          *"SELECT @@server_id, @@hostname, @@global.read_only, CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*) ;;
          *) return 1 ;;
        esac
        sample_count=$(cat "${TEST_DIR}/sample-count")
        sample_count=$((sample_count + 1))
        echo "${sample_count}" > "${TEST_DIR}/sample-count"
        if [ "$sample_count" -eq 1 ]; then
          printf '2\tmdb-mariadb-1\t0\t0-1-8550,0-2-8689\n'
        else
          printf '2\tmdb-mariadb-1\t0\t0-1-8553,0-2-8690\n'
        fi
      }
      When call sample_primary_for_divergence
      The status should be success
      The variable PRIMARY_SAMPLE_STABLE should eq "true"
      The variable PRIMARY_SAMPLE_GTID should eq "0-1-8553,0-2-8690"
      The variable PRIMARY_SAMPLE_LOG should include "attempt=2 host=mdb-mariadb.demo.svc.cluster.local server_id=2 resolved_endpoint=mdb-mariadb-1 read_only=0 gtid=0-1-8553,0-2-8690"
    End
  End

  Describe "setup_replication()"
    Context "when pod has empty gtid_slave_pos (fresh pod)"
      It "does NOT set gtid_slave_pos (fresh pod replicates from binlog start)"
        GTID_SET_CALLED=""
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*)  echo "" ;;
            *"gtid_slave_pos='"*) GTID_SET_CALLED="yes" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        touch "${TEST_DIR}/.replication-pending"
        When call setup_replication
        The variable GTID_SET_CALLED should eq ""
        The output should include "Replication started"
      End

      It "prepares an empty local KubeBlocks health check table after starting IO and before starting SQL"
        : > "${TEST_DIR}/call-log"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"START SLAVE IO_THREAD"*) echo "change-master" >> "${TEST_DIR}/call-log"; echo "start-io" >> "${TEST_DIR}/call-log" ;;
            *"CREATE TABLE IF NOT EXISTS kubeblocks.kb_health_check"*) echo "cleanup" >> "${TEST_DIR}/call-log" ;;
            *"START SLAVE SQL_THREAD"*) echo "start-sql" >> "${TEST_DIR}/call-log" ;;
            *"gtid_slave_pos;"*) echo "" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        When call setup_replication
        The contents of file "${TEST_DIR}/call-log" should eq "change-master
start-io
cleanup
start-sql"
        The file "${TEST_DIR}/log/fresh-replica-health-check-cleanup.log" should be file
        The output should include "Prepared local kubeblocks health check table"
      End

      It "repairs a local health check duplicate and restarts the SQL thread once"
        : > "${TEST_DIR}/call-log"
        query_count=0
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"START SLAVE IO_THREAD"*) echo "start-io" >> "${TEST_DIR}/call-log" ;;
            *"CREATE TABLE IF NOT EXISTS kubeblocks.kb_health_check"*) echo "cleanup" >> "${TEST_DIR}/call-log" ;;
            *"STOP SLAVE SQL_THREAD"*) echo "stop-sql" >> "${TEST_DIR}/call-log" ;;
            *"START SLAVE SQL_THREAD"*) echo "start-sql" >> "${TEST_DIR}/call-log" ;;
            *"gtid_slave_pos;"*) echo "" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          query_count=$(cat "${TEST_DIR}/query-count" 2>/dev/null || echo 0)
          query_count=$((query_count + 1))
          printf "%s" "${query_count}" > "${TEST_DIR}/query-count"
          if [ "${query_count}" -eq 1 ]; then
            cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: No
Last_IO_Errno: 0
Last_SQL_Errno: 1062
Last_SQL_Error: Error 'Duplicate entry' on table 'kubeblocks.kb_health_check'
EOF
          else
            cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
          fi
        }
        When call setup_replication
        The contents of file "${TEST_DIR}/call-log" should include "stop-sql"
        The contents of file "${TEST_DIR}/call-log" should include "cleanup"
        The contents of file "${TEST_DIR}/call-log" should include "start-sql"
        The output should include "after repairing kubeblocks health check replication error"
      End

      It "repairs a missing local health check table and restarts the SQL thread once"
        : > "${TEST_DIR}/call-log"
        query_count=0
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"START SLAVE IO_THREAD"*) echo "start-io" >> "${TEST_DIR}/call-log" ;;
            *"CREATE TABLE IF NOT EXISTS kubeblocks.kb_health_check"*) echo "cleanup" >> "${TEST_DIR}/call-log" ;;
            *"STOP SLAVE SQL_THREAD"*) echo "stop-sql" >> "${TEST_DIR}/call-log" ;;
            *"START SLAVE SQL_THREAD"*) echo "start-sql" >> "${TEST_DIR}/call-log" ;;
            *"gtid_slave_pos;"*) echo "" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          query_count=$(cat "${TEST_DIR}/query-count" 2>/dev/null || echo 0)
          query_count=$((query_count + 1))
          printf "%s" "${query_count}" > "${TEST_DIR}/query-count"
          if [ "${query_count}" -eq 1 ]; then
            cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: No
Last_IO_Errno: 0
Last_SQL_Errno: 1146
Last_SQL_Error: Error executing row event: 'Table 'kubeblocks.kb_health_check' doesn't exist'
EOF
          else
            cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
          fi
        }
        When call setup_replication
        The contents of file "${TEST_DIR}/call-log" should include "stop-sql"
        The contents of file "${TEST_DIR}/call-log" should include "cleanup"
        The contents of file "${TEST_DIR}/call-log" should include "start-sql"
        The output should include "after repairing kubeblocks health check replication error"
      End

      It "removes the .replication-pending flag"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        touch "${TEST_DIR}/.replication-pending"
        When call setup_replication
        The path "${TEST_DIR}/.replication-pending" should not be exist
        The output should include "Replication started"
      End

      It "clears any stale divergence marker on successful replication setup"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        touch "${TEST_DIR}/.replication-pending" "${TEST_DIR}/.replication-divergence-pending"
        When call setup_replication
        The path "${TEST_DIR}/.replication-divergence-pending" should not be exist
        The output should include "Replication started"
      End
    End

    Context "when pod has existing gtid_slave_pos (rejoining pod)"
      It "keeps the local gtid_slave_pos and does not align to primary"
        GTID_SET_CALLED=""
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-200" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*) echo "0-1-150" ;;
            *"gtid_slave_pos='"*) GTID_SET_CALLED="yes" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        When call setup_replication
        The variable GTID_SET_CALLED should eq ""
        The output should include "Replication started"
      End

      It "does not clear the local health table on an existing GTID rejoin"
        CLEANUP_CALLED=""
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-200" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"CREATE TABLE IF NOT EXISTS kubeblocks.kb_health_check"*) CLEANUP_CALLED="yes" ;;
            *"gtid_slave_pos;"*) echo "0-1-150" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: Yes
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        When call setup_replication
        The variable CLEANUP_CALLED should eq ""
        The output should include "Replication started"
      End
    End

    Context "when strict mode is ON and existing datadir has diverged GTID lineage"
      It "fails closed and keeps replication pending"
        CHANGE_MASTER_CALLED=""
        mkdir -p "${TEST_DIR}/mysql"
        touch "${TEST_DIR}/.replication-ready" "${TEST_DIR}/.replication-pending"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*)   echo "0-2-8689" ;;
          esac
        }
        host_sql() {
          case "$*" in
            *"@"*) echo "2	mdb-mariadb-1	0	0-1-8550,0-2-8689" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_strict_mode"*)  echo "ON" ;;
            *"gtid_binlog_state"*) echo "0-1-8551" ;;
            *"gtid_slave_pos;"*)   echo "0-1-8283" ;;
            *"CHANGE MASTER TO"*)  CHANGE_MASTER_CALLED="yes" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        When call setup_replication
        The status should be failure
        The variable CHANGE_MASTER_CALLED should eq ""
        The path "${TEST_DIR}/.replication-pending" should be exist
        The path "${TEST_DIR}/.replication-divergence-pending" should be exist
        The output should include "GTID divergence detected"
        The stderr should include "phase: gtid-divergence-fail-closed"
        The stderr should include "next-retry-safe: no"
      End

      It "persists divergence decision evidence for later proof collection"
        mkdir -p "${TEST_DIR}/mysql"
        export POD_NAME="mdb-mariadb-0"
        ACTIVE_PRIMARY_HOST="${PRIMARY_HOST}"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*)   echo "0-2-8689" ;;
          esac
        }
        host_sql() {
          case "$*" in
            *"@"*) echo "2	mdb-mariadb-1	0	0-1-8550,0-2-8689" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_strict_mode"*)  echo "ON" ;;
            *"gtid_binlog_state"*) echo "0-1-8551" ;;
            *"gtid_slave_pos;"*)   echo "0-1-8283" ;;
            *"SHOW SLAVE STATUS"*) echo "Master_Host	primary	Slave_IO_Running	No" ;;
            *) : ;;
          esac
        }
        When call setup_replication
        The status should be failure
        The output should include "GTID divergence detected"
        The file "${TEST_DIR}/log/replication-divergence.log" should be file
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "branch=fail_closed_for_gtid_divergence"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "pod_name=mdb-mariadb-0"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "active_primary_host=mdb-mariadb.demo.svc.cluster.local"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "primary_sample_stable=true"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "primary_resolved_endpoint=mdb-mariadb-1"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "primary_server_id=2"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "attempt=1 host=mdb-mariadb.demo.svc.cluster.local server_id=2 resolved_endpoint=mdb-mariadb-1 read_only=0 gtid=0-1-8550,0-2-8689"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "local_gtid_binlog_state=0-1-8551"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "primary_gtid_binlog_state=0-1-8550,0-2-8689"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "slave_status_begin"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "Master_Host	primary	Slave_IO_Running	No"
        The contents of file "${TEST_DIR}/.replication-divergence-pending" should include "branch=fail_closed_for_gtid_divergence"
        The contents of file "${TEST_DIR}/.replication-divergence-pending" should include "primary_resolved_endpoint=mdb-mariadb-1"
        The contents of file "${TEST_DIR}/.replication-divergence-pending" should include "primary_gtid_binlog_state=0-1-8550,0-2-8689"
        The stderr should include "phase: gtid-divergence-fail-closed"
        The stderr should include "next-retry-safe: no"
      End

      It "does not fail closed when primary sampling is unstable across retries"
        mkdir -p "${TEST_DIR}/mysql"
        export POD_NAME="mdb-mariadb-0"
        ACTIVE_PRIMARY_HOST="${PRIMARY_HOST}"
        echo 0 > "${TEST_DIR}/sample-count"
        host_sql() {
          case "$*" in
            *"@"*)
              sample_count=$(cat "${TEST_DIR}/sample-count")
              sample_count=$((sample_count + 1))
              echo "${sample_count}" > "${TEST_DIR}/sample-count"
              if [ "$sample_count" -eq 1 ]; then
                echo "2	mdb-mariadb-1	0	0-1-8550,0-2-8689"
              else
                echo "1	mdb-mariadb-0	0	0-1-8551"
              fi
              ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_strict_mode"*)  echo "ON" ;;
            *"gtid_binlog_state"*) echo "0-1-8551" ;;
            *"SHOW SLAVE STATUS"*) echo "Master_Host	primary	Slave_IO_Running	Yes" ;;
            *) : ;;
          esac
        }
        When call fail_closed_for_gtid_divergence
        The status should be failure
        The path "${TEST_DIR}/.replication-divergence-pending" should not be exist
        The file "${TEST_DIR}/log/replication-divergence.log" should be file
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "decision=sampling-instability"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "attempt=1 host=mdb-mariadb.demo.svc.cluster.local server_id=2 resolved_endpoint=mdb-mariadb-1 read_only=0 gtid=0-1-8550,0-2-8689"
        The contents of file "${TEST_DIR}/log/replication-divergence.log" should include "attempt=2 host=mdb-mariadb.demo.svc.cluster.local server_id=1 resolved_endpoint=mdb-mariadb-0 read_only=0 gtid=0-1-8551"
      End
    End

    Context "when rejoin hits GTID 1950 before primary truth stabilizes"
      It "keeps replication pending for retry instead of latching divergence"
        mkdir -p "${TEST_DIR}/mysql"
        export POD_NAME="mdb-mariadb-1"
        ACTIVE_PRIMARY_HOST="${PRIMARY_HOST}"
        echo 0 > "${TEST_DIR}/sample-count"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-900" ;;
          esac
        }
        host_sql() {
          case "$*" in
            *"SELECT @@server_id, @@hostname, @@global.read_only, CONCAT_WS"*gtid_binlog_state*gtid_slave_pos*)
              sample_count=$(cat "${TEST_DIR}/sample-count")
              sample_count=$((sample_count + 1))
              echo "${sample_count}" > "${TEST_DIR}/sample-count"
              if [ "$sample_count" -le 3 ]; then
                echo "2	mdb-mariadb-0	0	0-1-899,0-2-469"
              elif [ "$sample_count" -eq 4 ]; then
                echo "2	mdb-mariadb-0	0	0-1-900,0-2-469"
              else
                echo "1	mdb-mariadb-1	0	0-1-900"
              fi
              ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_strict_mode"*)  echo "ON" ;;
            *"gtid_binlog_state"*) echo "0-1-382,0-2-469" ;;
            *"gtid_slave_pos;"*)   echo "0-1-300" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Yes
Slave_SQL_Running: No
Last_IO_Errno: 0
Last_SQL_Errno: 1950
Last_SQL_Error: An attempt was made to binlog GTID 0-1-470 which would create an out-of-order sequence number with existing GTID 0-2-470, and gtid strict mode is enabled
EOF
        }
        touch "${TEST_DIR}/.replication-pending"
        When call setup_replication
        The status should be failure
        The path "${TEST_DIR}/.replication-pending" should be exist
        The path "${TEST_DIR}/.replication-divergence-pending" should not be exist
        The output should include "GTID out-of-order (1950) before primary truth stabilized"
        The stderr should include "phase: gtid-out-of-order-transient"
        The stderr should include "next-retry-safe: yes"
      End
    End

    Context "when slave is not yet ready for rejoin (Slave_IO_Running still Connecting)"
      It "returns failure with classified slave-not-yet-ready-for-rejoin retry=yes (alpha.110 implicit rc=0 bug fix)"
        # Regression guard for alpha.110 implicit rc=0 bug: that release returned rc=0
        # from this branch because the last statement was an echo (no explicit return 1).
        # alpha.113 reclassifies as slave-not-yet-ready-for-rejoin + retry=yes so kbagent
        # re-fires memberJoin until slave actually converges.
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*)   echo "" ;;
            *"SHOW SLAVE STATUS"*) echo "some-slave-status-row" ;;
            *) : ;;
          esac
        }
        query_slave_status_verbose() {
          cat <<'EOF'
Slave_IO_Running: Connecting
Slave_SQL_Running: No
Last_IO_Errno: 0
Last_SQL_Errno: 0
EOF
        }
        When call setup_replication
        The status should be failure
        The path "${TEST_DIR}/.replication-pending" should be exist
        The output should include "WARNING: replication rejoin not yet healthy"
        The stderr should include "phase: slave-not-yet-ready-for-rejoin"
        The stderr should include "next-retry-safe: yes"
        The stderr should include "Slave_IO_Running: Connecting"
        The stderr should include "Slave_SQL_Running: No"
      End
    End
  End

  Describe "replication_member_join_diagnose_not_ready()"
    Context "emits structured stderr with action label, phase, and retry-safe"
      It "writes the action label, phase, and next-retry-safe to stderr"
        export KB_CLUSTER_NAME="mdb-cluster"
        export POD_NAME="mdb-mariadb-1"
        ACTIVE_PRIMARY_HOST="mdb-mariadb.demo.svc.cluster.local"
        When call replication_member_join_diagnose_not_ready "primary-not-yet-reachable" "  probe_primary_host: mdb-mariadb.demo.svc.cluster.local" "yes"
        The status should be success
        The stderr should include "action: replication-member-join"
        The stderr should include "phase: primary-not-yet-reachable"
        The stderr should include "cluster: mdb-cluster"
        The stderr should include "pod: mdb-mariadb-1"
        The stderr should include "probe_primary_host: mdb-mariadb.demo.svc.cluster.local"
        The stderr should include "next-retry-safe: yes"
      End

      It "supports retry-safe: no for operator-attention failures"
        When call replication_member_join_diagnose_not_ready "change-master-failed" "  master_host: pri" "no"
        The status should be success
        The stderr should include "phase: change-master-failed"
        The stderr should include "next-retry-safe: no"
      End
    End
  End

  Describe "probe_primary_or_defer() single-shot"
    Context "when PRIMARY_HOST accepts SELECT 1"
      It "sets ACTIVE_PRIMARY_HOST and returns success"
        host_sql() {
          case "$1" in
            "${PRIMARY_HOST}") return 0 ;;
            *) return 1 ;;
          esac
        }
        ACTIVE_PRIMARY_HOST=""
        When call probe_primary_or_defer
        The status should be success
        The variable ACTIVE_PRIMARY_HOST should eq "${PRIMARY_HOST}"
      End
    End

    Context "when PRIMARY_HOST is unreachable on pod-0"
      It "defers without trying bootstrap fallback and writes retry-safe: yes diagnose"
        export POD_NAME="mdb-mariadb-0"
        POD_INDEX="0"
        host_sql() { return 1; }
        ACTIVE_PRIMARY_HOST=""
        When call probe_primary_or_defer
        The status should be failure
        The variable ACTIVE_PRIMARY_HOST should eq ""
        The stderr should include "phase: primary-not-yet-reachable"
        The stderr should include "next-retry-safe: yes"
      End
    End

    Context "when PRIMARY_HOST unreachable on pod-1 and bootstrap primary is writable"
      It "falls back to BOOTSTRAP_PRIMARY_HOST and returns success"
        export POD_NAME="mdb-mariadb-1"
        POD_INDEX="1"
        host_sql() {
          case "$*" in
            *"${BOOTSTRAP_PRIMARY_HOST}"*"read_only"*) echo "0"; return 0 ;;
            *) return 1 ;;
          esac
        }
        ACTIVE_PRIMARY_HOST=""
        When call probe_primary_or_defer
        The status should be success
        The variable ACTIVE_PRIMARY_HOST should eq "${BOOTSTRAP_PRIMARY_HOST}"
        The output should include "Using bootstrap primary"
      End
    End

    Context "when neither PRIMARY_HOST nor bootstrap primary are reachable on pod-1"
      It "defers with retry-safe: yes"
        export POD_NAME="mdb-mariadb-1"
        POD_INDEX="1"
        host_sql() { return 1; }
        ACTIVE_PRIMARY_HOST=""
        When call probe_primary_or_defer
        The status should be failure
        The variable ACTIVE_PRIMARY_HOST should eq ""
        The stderr should include "phase: primary-not-yet-reachable"
        The stderr should include "next-retry-safe: yes"
        The stderr should include "pod_index: 1"
      End
    End

    Context "when PRIMARY_HOST unreachable on pod-1 but bootstrap primary is read_only"
      It "defers because bootstrap is not writable (read_only != 0)"
        export POD_NAME="mdb-mariadb-1"
        POD_INDEX="1"
        host_sql() {
          case "$*" in
            *"${BOOTSTRAP_PRIMARY_HOST}"*"read_only"*) echo "1"; return 0 ;;
            *) return 1 ;;
          esac
        }
        ACTIVE_PRIMARY_HOST=""
        When call probe_primary_or_defer
        The status should be failure
        The variable ACTIVE_PRIMARY_HOST should eq ""
        The stderr should include "next-retry-safe: yes"
      End
    End
  End

  Describe "main() self-primary guard"
    Context "when this pod is the primary"
      It "skips replication setup and exits 0"
        local_sql()         { echo "100"; }
        primary_sql()       { echo "100"; }
        probe_primary_or_defer() { return 0; }
        When call main
        The status should be success
        The output should include "Already primary"
      End
    End

    Context "when slave is already running"
      It "skips reconfiguration and exits 0"
        local_sql() {
          case "$*" in
            *"server_id"*)         echo "101" ;;
            *"SHOW SLAVE STATUS"*) echo "some-row" ;;
            *"Slave_running"*)     echo "Slave_running	ON" ;;
          esac
        }
        primary_sql()      { echo "100"; }
        probe_primary_or_defer() { return 0; }
        When call main
        The status should be success
        The output should include "Nothing to do"
      End
    End

    Context "when PRIMARY_HOST is unreachable but slave is already running"
      It "returns success without probing PRIMARY_HOST"
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "some-row" ;;
            *"Slave_running"*)     printf 'Slave_running\tON\n' ;;
          esac
        }
        probe_primary_or_defer() { echo "should-not-be-called"; return 1; }
        When call main
        The status should be success
        The output should include "Nothing to do"
        The output should not include "should-not-be-called"
      End
    End
  End

  Describe "setup_replication() rc=1 paths MUST write .replication-pending marker (regression guard for roleProbe stuck-initializing window)"
    setup_pending_guard() {
      rm -f "${TEST_DIR}/.replication-ready" "${TEST_DIR}/.replication-pending" "${TEST_DIR}/.replication-divergence-pending"
    }
    BeforeEach "setup_pending_guard"

    Context "fresh-pod CHANGE MASTER + START IO failed"
      It "writes .replication-pending before returning failure"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-100" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*) echo "" ;;
            *"STOP SLAVE"*) return 1 ;;
            *) : ;;
          esac
        }
        When call setup_replication
        The status should be failure
        The output should be present
        The path "${TEST_DIR}/.replication-pending" should be exist
        The stderr should include "phase: change-master-or-start-io-failed"
      End
    End

    Context "rejoining-pod CHANGE MASTER failed"
      It "writes .replication-pending before returning failure"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-200" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*) echo "0-1-150" ;;
            *"STOP SLAVE"*) return 1 ;;
            *) : ;;
          esac
        }
        When call setup_replication
        The status should be failure
        The output should be present
        The path "${TEST_DIR}/.replication-pending" should be exist
        The stderr should include "phase: change-master-failed"
      End
    End

    Context "SHOW SLAVE STATUS empty after successful CHANGE MASTER"
      It "writes .replication-pending before returning failure"
        primary_sql() {
          case "$*" in
            *"gtid_binlog_pos"*) echo "0-1-300" ;;
          esac
        }
        local_sql() {
          case "$*" in
            *"gtid_slave_pos;"*) echo "0-1-250" ;;
            *"STOP SLAVE"*) : ;;
            *"SHOW SLAVE STATUS"*) echo "" ;;
            *) : ;;
          esac
        }
        When call setup_replication
        The status should be failure
        The output should be present
        The path "${TEST_DIR}/.replication-pending" should be exist
        The stderr should include "phase: slave-config-not-persisted"
      End
    End
  End

  Describe "main() rc=1 paths MUST write .replication-pending marker (regression guard for roleProbe stuck-initializing window)"
    setup_main_guard() {
      rm -f "${TEST_DIR}/.replication-ready" "${TEST_DIR}/.replication-pending" "${TEST_DIR}/.replication-divergence-pending"
    }
    BeforeEach "setup_main_guard"

    Context "MARIADB_CLI unavailable"
      It "writes .replication-pending before returning failure"
        export MARIADB_CLI=""
        When call main
        The status should be failure
        The output should be present
        The path "${TEST_DIR}/.replication-pending" should be exist
        The stderr should include "phase: mariadb-cli-unavailable"
      End
    End

    Context "probe_primary_or_defer fails"
      It "writes .replication-pending before returning failure"
        local_sql() {
          case "$*" in
            *"SHOW SLAVE STATUS"*) echo "" ;;
            *) : ;;
          esac
        }
        is_slave_running() { return 1; }
        probe_primary_or_defer() { return 1; }
        When call main
        The status should be failure
        The path "${TEST_DIR}/.replication-pending" should be exist
      End
    End
  End

  Describe "PRIMARY_HOST default contract"
    Context "when CLUSTER_DOMAIN is overridden"
      It "builds PRIMARY_HOST from CLUSTER_DOMAIN"
        When run sh -c '
          unset PRIMARY_HOST
          export CLUSTER_NAME="mdb"
          export COMPONENT_NAME="mariadb"
          export CLUSTER_NAMESPACE="demo"
          export CLUSTER_DOMAIN="custom.local"
          export __SOURCED__=1
          . ../scripts/replication-member-join.sh
          printf "%s" "$PRIMARY_HOST"
        '
        The status should be success
        The output should eq "mdb-mariadb.demo.svc.custom.local"
      End
    End
  End

  Describe "resolve_mariadb_cli()"
    Context "when mariadb is not in PATH but MYSQL_CLIENT_DIR/bin/mariadb exists"
      It "falls back to the copied client under /tools"
        mkdir -p "${TEST_DIR}/mysql-client/bin" "${TEST_DIR}/empty-path"
        touch "${TEST_DIR}/mysql-client/bin/mariadb"
        chmod +x "${TEST_DIR}/mysql-client/bin/mariadb"
        When run sh -c "
          PATH='${TEST_DIR}/empty-path'
          unset MARIADB_CLI
          export MYSQL_CLIENT_DIR='${TEST_DIR}/mysql-client'
          export __SOURCED__=1
          . ../scripts/replication-member-join.sh
          printf '%s' \"\$MARIADB_CLI\"
        "
        The status should be success
        The output should eq "${TEST_DIR}/mysql-client/bin/mariadb"
      End
    End
  End

  Describe "business GTID coverage"
    It "keeps the greatest same-source sequence and falls back only when that source is absent"
      When call gtid_state_is_covered_by "1-2-8,2-3-09" "1-2-8,1-2-3,2-4-10,2-5-2"
      The status should be success
    End

    It "rejects a missing transaction even if another server advanced the domain"
      When call gtid_state_is_covered_by "1-2-18446744073709551614" "1-2-18446744073709551613,1-3-18446744073709551615"
      The status should be failure
    End

    invalid_gtids() {
      for bad in "x-2-3" "1-x-3" "4294967294-x-3" "1--4" "-2-3" "1-2-3-4" "1-2-+4" "4294967294-1-x"; do
        if gtid_state_is_covered_by "$bad" "1-2-10" 4294967294 ||
           gtid_state_is_covered_by "1-2-9" "1-2-10,$bad" 4294967294; then
          return 1
        fi
      done
    }
    It "validates both sides before skipping the heartbeat domain"
      When call invalid_gtids
      The status should be success
    End

    It "uses the same lossless comparison in both replication scripts"
      compare_gtid_functions() {
        for script in entrypoint member-join; do
          sed -n '/^gtid_state_is_covered_by() {$/,/^}$/p' \
            "$SHELLSPEC_CWD/addons/mariadb/scripts/replication-$script.sh" > "$TEST_DIR/$script"
        done
        cmp "$TEST_DIR/entrypoint" "$TEST_DIR/member-join"
      }
      When call compare_gtid_functions
      The status should be success
    End

    It "ignores isolated heartbeat writes in successive samples and in the final comparison"
      mkdir "$TEST_DIR/mysql"
      local_sql() {
        case "$*" in
          *gtid_strict_mode*) echo ON ;;
          *CONCAT_WS*gtid_binlog_state*gtid_slave_pos*) echo "1-2-10,4294967294-1-2041" ;;
          *server_id*) echo 2 ;;
          *"STOP SLAVE"*) touch "$TEST_DIR/stopped" ;;
        esac
      }
      host_sql() {
        case "$*" in
          *CONCAT_WS*gtid_binlog_state*gtid_slave_pos*) ;;
          *) return 1 ;;
        esac
        seq=2040
        [ ! -f "$TEST_DIR/sample" ] || seq=1493
        touch "$TEST_DIR/sample"
        printf '1\tmdb-mariadb-0\tOFF\t1-2-10,4294967294-1-%s,4294967294-2-2038\n' "$seq"
      }
      PRIMARY_SAMPLE_RETRIES=2
      When call fail_closed_for_gtid_divergence
      The status should be failure
      The variable PRIMARY_SAMPLE_STABLE should equal true
      The variable PRIMARY_SAMPLE_GTID should equal "1-2-10,4294967294-1-1493,4294967294-2-2038"
      The path "$TEST_DIR/stopped" should not be exist
    End
  End

  Describe "writable peer samples"
    Context "sample rejection"
      Parameters
        1 mdb-mariadb-0 ON
        1 mdb-mariadb-0 1
        1 mdb-mariadb-1 OFF
        1 mdb-mariadb-1.mdb-mariadb-headless.demo.svc 0
        2 mdb-mariadb-0 0
      End
      It "rejects server $1 host $2 read_only=$3 after logging the sample"
        POD_NAME=mdb-mariadb-1 PRIMARY_SAMPLE_RETRIES=1 ACTIVE_PRIMARY_HOST="$PRIMARY_HOST"
        sample_sid="$1" sample_endpoint="$2" sample_ro="$3"
        local_sql() { echo 2; }
        host_sql() { printf '%s\t%s\t%s\t1-1-9\n' "$sample_sid" "$sample_endpoint" "$sample_ro"; }
        When call sample_primary_for_divergence
        The status should be failure
        The variable PRIMARY_SAMPLE_STABLE should equal false
        The variable PRIMARY_SAMPLE_LOG should include "server_id=$1 resolved_endpoint=$2 read_only=$3"
      End
    End

    check_self_hosts() {
      POD_NAME=mdb-mariadb-1 HEADLESS_HOST=db-headless.ns.svc.cluster.local
      local_sql() { return 1; }
      primary_sql() { return 1; }
      host_sql() { touch "$TEST_DIR/probed"; }
      for ACTIVE_PRIMARY_HOST in "$POD_NAME" "$POD_NAME.$HEADLESS_HOST"; do
        is_self_primary || return 1
        if sample_primary_for_divergence; then return 1; fi
      done
    }
    It "recognizes local short and headless hostnames before probing"
      When call check_self_hosts
      The status should be success
      The path "$TEST_DIR/probed" should not be exist
    End

    It "accepts a writable bootstrap host reporting off"
      POD_INDEX=1 BOOTSTRAP_PRIMARY_HOST=pod-0
      host_sql() { [ "$1" = pod-0 ] || return 1; echo off; }
      When call probe_primary_or_defer
      The status should be success
      The output should include "Using bootstrap primary"
      The variable ACTIVE_PRIMARY_HOST should equal pod-0
    End
  End

  Describe "memberJoin role checks under /bin/sh with set -e"
    install_join_stubs() {
      export POD_NAME=mdb-mariadb-1 PRIMARY_SAMPLE_RETRIES=1
      export SYNCERCTL_BIN="$TEST_DIR/syncerctl" MARIADB_CLI="$TEST_DIR/mariadb"
      export PATH="$TEST_DIR:$PATH"
      export JOIN_ROLE=secondary JOIN_RC=0 JOIN_SCENARIO=normal JOIN_COUNT=1 JOIN_COUNT_RC=0 JOIN_CHANGE_RC=0
      mkdir "$TEST_DIR/mysql"
      : > "$TEST_DIR/actions"
      cat > "$SYNCERCTL_BIN" <<'EOF'
#!/bin/sh
[ "$*" = "--host 127.0.0.1 --port 3601 getrole" ] || exit 99
case "$JOIN_SCENARIO" in
  fence|change|transient)
    echo probe >> "$MARIADB_DATADIR/roles"
    n=$(wc -l < "$MARIADB_DATADIR/roles")
    if [ "$n" -eq 1 ] || { [ "$JOIN_SCENARIO" = transient ] && [ "$n" -gt 2 ]; }; then
      echo secondary
      exit 0
    fi ;;
esac
printf '%s\r\n' "$JOIN_ROLE" >&2
exit "$JOIN_RC"
EOF
      cat > "$MARIADB_CLI" <<'EOF'
#!/bin/sh
actions="$MARIADB_DATADIR/actions"
case "$*" in
  *"SELECT COUNT("*kb_health_check*) printf ' %s\r\n' "$JOIN_COUNT"; exit "$JOIN_COUNT_RC" ;;
  *"SELECT 1;"*) echo probe >> "$actions"; [ "$JOIN_SCENARIO" != down ] ;;
  *"SELECT @@global.read_only;"*) exit 1 ;;
  *"SELECT @@server_id, @@hostname,"*CONCAT_WS*gtid_binlog_state*gtid_slave_pos*)
    echo sample >> "$actions"
    sid=1 endpoint=mdb-mariadb-0 ro=0
    case "$JOIN_SCENARIO" in
      ON|1) ro="$JOIN_SCENARIO" ;;
      self-sid) sid=2 ;;
      self-endpoint) endpoint="$POD_NAME" ;;
      partial-peer) printf '1\tmdb-mariadb-0\t0\t1-2-10\n'; exit 1 ;;
      malformed-peer) printf '1\tmdb-mariadb-0\t0\t1-2-10,4294967294-x-5\n'; exit 0 ;;
      empty-peer-gtid) printf '1\tmdb-mariadb-0\t0\t\n'; exit 0 ;;
    esac
    printf '%s\t%s\t%s\t1-2-10,4294967294-1-1493\n' "$sid" "$endpoint" "$ro" ;;
  *"SELECT @@server_id;"*)
    case "$*" in *-h127.0.0.1* ) echo 2 ;; *) if [ "$JOIN_SCENARIO" = self ]; then echo 2; else echo 1; fi ;; esac ;;
  *gtid_strict_mode*) echo ON ;;
  *CONCAT_WS*gtid_binlog_state*gtid_slave_pos*)
    echo merged >> "$actions"
    case "$JOIN_SCENARIO" in
      fence|transient) echo 1-2-11 ;;
      local-gtid-error) echo 1-2-10; exit 1 ;;
      *) echo 1-2-10,4294967294-1-2041 ;;
    esac ;;
  *gtid_binlog_pos*|*gtid_slave_pos*) echo 1-2-10 ;;
  *"SHOW SLAVE STATUS"*"G"*)
    if [ "$JOIN_SCENARIO" = race1950 ]; then
      touch "$MARIADB_DATADIR/.replication-divergence-pending"
      printf 'Last_SQL_Errno: 1950\nLast_SQL_Error: out-of-order\n'
    else
      printf 'Slave_IO_Running: Yes\nSlave_SQL_Running: Yes\nLast_IO_Errno: 0\nLast_SQL_Errno: 0\n'
    fi ;;
  *"SHOW SLAVE STATUS"*) if grep -q change "$actions"; then echo configured; fi ;;
  *"CHANGE MASTER TO"*) echo change >> "$actions"; exit "$JOIN_CHANGE_RC" ;;
  *"STOP SLAVE"*) echo fence >> "$actions" ;;
  *"SET GLOBAL read_only = 0"*) echo unlock >> "$actions" ;;
esac
EOF
      chmod +x "$SYNCERCTL_BIN" "$MARIADB_CLI"
    }
    BeforeEach "install_join_stubs"
    run_join() {
      ( unset __SOURCED__; /bin/sh "$SHELLSPEC_CWD/addons/mariadb/scripts/replication-member-join.sh" ) \
        > "$TEST_DIR/out" 2> "$TEST_DIR/err"
    }

    It "returns a real nonzero role status even with primary output on stderr"
      JOIN_ROLE=primary JOIN_RC=255
      When call query_local_syncer_role
      The status should equal 255
      The output should equal primary
    End

    It "defers an explicitly missing syncerctl instead of using the no-tool fallback"
      SYNCERCTL_BIN="$TEST_DIR/not-installed"
      When call query_local_syncer_role
      The status should equal 1
    End

    It "treats a configured but non-executable syncerctl as uncertain"
      chmod -x "$SYNCERCTL_BIN"
      When call query_local_syncer_role
      The status should equal 1
    End

    Context "early role check"
      Parameters
        primary 0 local-syncer-primary-reconciling
        "promotion in progress" 255 local-syncer-role-uncertain
        primary 124 local-syncer-role-uncertain
      End
      It "preserves markers before an unreachable Service probe on role $1 rc $2"
        JOIN_ROLE="$1" JOIN_RC="$2" JOIN_SCENARIO=down
        touch "$TEST_DIR/.replication-ready" "$TEST_DIR/.replication-divergence-pending"
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/actions" should be blank
        The contents of file "$TEST_DIR/err" should include "phase: $3"
        The contents of file "$TEST_DIR/err" should include "next-retry-safe: yes"
        The file "$TEST_DIR/.replication-ready" should be exist
        The file "$TEST_DIR/.replication-divergence-pending" should be exist
      End
    End

    It "skips an already published primary without touching replication"
      JOIN_ROLE=primary
      touch "$TEST_DIR/.replication-ready" "$TEST_DIR/.primary-read-write-ready"
      When call run_join
      The status should be success
      The contents of file "$TEST_DIR/actions" should be blank
    End

    Context "role changes while sampling"
      Parameters
        fence primary 0
        fence "promotion in progress" 255
        change primary 0
        change "promotion in progress" 255
      End
      It "rechecks the role before $1 when the initial secondary becomes $2"
        JOIN_SCENARIO="$1" JOIN_ROLE="$2" JOIN_RC="$3"
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/actions" should include "sample"
        The contents of file "$TEST_DIR/actions" should not include "change"
        The contents of file "$TEST_DIR/actions" should not include "fence"
        The contents of file "$TEST_DIR/err" should include "next-retry-safe: yes"
        The file "$TEST_DIR/.replication-pending" should be exist
        The path "$TEST_DIR/.replication-divergence-pending" should not be exist
      End
    End

    Context "one failed role probe before fencing a divergent replica"
      Parameters
        255 "promotion in progress"
        124 "timeout"
      End
      It "ends the join on rc $1 even if the next probe would return secondary"
        JOIN_SCENARIO=transient JOIN_RC="$1" JOIN_ROLE="$2"
        echo evidence > "$TEST_DIR/.replication-divergence-pending"
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/roles" should equal "probe
probe"
        The contents of file "$TEST_DIR/err" should include "phase: local-syncer-role-uncertain"
        The contents of file "$TEST_DIR/err" should include "syncer_rc: $1"
        The contents of file "$TEST_DIR/err" should include "next-retry-safe: yes"
        The contents of file "$TEST_DIR/actions" should include sample
        The contents of file "$TEST_DIR/actions" should not include change
        The contents of file "$TEST_DIR/actions" should not include fence
        The contents of file "$TEST_DIR/.replication-divergence-pending" should equal evidence
      End
    End

    Context "invalid GTID comparison after the initial Service probe"
      Parameters
        ON
        1
        self-sid
        self-endpoint
        empty-peer-gtid
        partial-peer
        malformed-peer
        local-gtid-error
      End
      It "preserves divergence evidence and defers CHANGE MASTER on $1"
        JOIN_SCENARIO="$1" JOIN_CHANGE_RC=1
        echo evidence > "$TEST_DIR/.replication-divergence-pending"
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/err" should include "phase: primary-sample-unstable-or-invalid"
        The contents of file "$TEST_DIR/err" should include "next-retry-safe: yes"
        The contents of file "$TEST_DIR/actions" should not include change
        The contents of file "$TEST_DIR/actions" should not include fence
        The file "$TEST_DIR/.replication-pending" should be exist
        The contents of file "$TEST_DIR/.replication-divergence-pending" should equal evidence
      End
    End

    It "does not open writes on a secondary behind a stale self route"
      JOIN_SCENARIO=self
      touch "$TEST_DIR/.replication-divergence-pending"
      When call run_join
      The status should equal 1
      The contents of file "$TEST_DIR/err" should include "primary-service-stale-self-route"
      The contents of file "$TEST_DIR/actions" should not include unlock
      The file "$TEST_DIR/.replication-divergence-pending" should be exist
      The path "$TEST_DIR/.replication-ready" should not be exist
    End

    Context "pending markers"
      Parameters
        down
        race1950
      End
      It "keeps a divergence marker when the Service or replication is unstable ($1)"
        JOIN_SCENARIO="$1"
        if [ "$1" = down ]; then touch "$TEST_DIR/.replication-divergence-pending"; fi
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/err" should include "next-retry-safe: yes"
        The file "$TEST_DIR/.replication-divergence-pending" should be exist
      End
    End

    It "permits cold replay only when the database confirms the heartbeat table is absent"
      JOIN_ROLE="database is not ready" JOIN_RC=255 JOIN_COUNT=0
      When call run_join
      The status should be success
      The contents of file "$TEST_DIR/actions" should include merged
      The contents of file "$TEST_DIR/actions" should include change
      The file "$TEST_DIR/.replication-ready" should be exist
    End

    Context "cold-start errors"
      Parameters
        1 0
        0 1
        0 ""
      End
      It "defers cold replay on table count '$2' with SQL status $1"
        JOIN_ROLE="database is not ready" JOIN_RC=255 JOIN_COUNT="$2" JOIN_COUNT_RC="$1"
        When call run_join
        The status should equal 1
        The contents of file "$TEST_DIR/err" should include "local-syncer-role-uncertain"
        The contents of file "$TEST_DIR/actions" should be blank
        The file "$TEST_DIR/.replication-pending" should be exist
      End
    End
  End
End
