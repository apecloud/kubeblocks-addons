# shellcheck shell=bash

Describe "MariaDB replication pod-0 DCS bootstrap grace"
  ENTRYPOINT="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  # Sourcing the whole entrypoint would initialize the data directory and start MariaDB.
  entrypoint_function() {
    awk -v signature="$1() {" '
      $0 == signature { inside = 1 }
      inside { print }
      inside && /^}$/ { exit }
    ' "$ENTRYPOINT"
  }

  Describe "entrypoint functions"
    setup() {
      DATA_DIR=$(mktemp -d)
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

    setup_dcs_probe() {
      unset SYNCER_DCS_LEADER_CONFIGMAP_NAME KB_CLUSTER_COMP_NAME CLUSTER_COMPONENT_NAME
      unset KB_CLUSTER_NAME KB_COMP_NAME KB_NAMESPACE POD_NAMESPACE
      CLUSTER_NAME=db COMPONENT_NAME=mariadb CLUSTER_NAMESPACE=demo POD_INDEX=0
      eval "$(entrypoint_function syncer_dcs_leader_status)"
      eval "$(entrypoint_function query_dcs_leader)"
      eval "$(entrypoint_function pod0_dcs_uninitialized_bootstrap_allowed)"
      eval "$(entrypoint_function syncer_dcs_leader_configmap_absent)"
      SYNCERCTL_BIN="$DATA_DIR/syncerctl"
      cat > "$SYNCERCTL_BIN" <<'EOF'
#!/bin/sh
[ "$1" = dcs-leader-status ] || exit 2
echo "$*" > "$0.called"
if [ "$STDERR_ONLY" = 1 ]; then exec >&2; fi
echo "${DCS_MESSAGE:-syncer DCS leader configmap db-mariadb-leader is not found.}"
exit "${DCS_RC:-1}"
EOF
      chmod +x "$SYNCERCTL_BIN"
    }

    check_dcs_probe() {
      setup_dcs_probe
      expect_rc 0 syncer_dcs_leader_configmap_absent &&
        DCS_MESSAGE="syncer DCS leader configmap db-mariadb-leader exists but leader is empty." expect_rc 1 syncer_dcs_leader_configmap_absent &&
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

    check_leader() {
      setup_dcs_probe
      DCS_MESSAGE="syncer DCS leader configmap db-mariadb-leader exists with leader db-mariadb-1."
      export DCS_MESSAGE
      DCS_RC=0 query_dcs_leader || return 1
      grep -qx 'dcs-leader-status --configmap db-mariadb-leader -n demo' "$SYNCERCTL_BIN.called" &&
        DCS_RC=1 expect_rc 1 query_dcs_leader &&
        DCS_RC=0 DCS_MESSAGE="syncer DCS leader configmap db-mariadb-leader exists but leader is empty." expect_rc 1 query_dcs_leader &&
        DCS_RC=0 DCS_MESSAGE="incomplete" expect_rc 1 query_dcs_leader
    }

    It "extracts only a successful syncer 0.8.2 leader response with explicit DCS arguments"
      When call check_leader
      The status should be success
      The output should equal db-mariadb-1
    End

    check_arguments() {
      setup_dcs_probe
      CLUSTER_NAME="" expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed &&
        COMPONENT_NAME="" expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed &&
        CLUSTER_NAMESPACE="" expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed &&
        POD_INDEX=1 expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed || return 1
      touch "$DATA_DIR/.prestop-fence-started"
      expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed && [ ! -e "$SYNCERCTL_BIN.called" ] || return 1
      rm "$DATA_DIR/.prestop-fence-started"
      CLUSTER_COMPONENT_NAME=alt POD_NAMESPACE=pod
      pod0_dcs_uninitialized_bootstrap_allowed &&
        grep -qx 'dcs-leader-status --configmap alt-leader -n pod' "$SYNCERCTL_BIN.called" || return 1
      KB_CLUSTER_COMP_NAME=kb KB_NAMESPACE=ns
      pod0_dcs_uninitialized_bootstrap_allowed &&
        grep -qx 'dcs-leader-status --configmap kb-leader -n ns' "$SYNCERCTL_BIN.called" &&
        SYNCER_DCS_LEADER_CONFIGMAP_NAME=custom pod0_dcs_uninitialized_bootstrap_allowed &&
        grep -qx 'dcs-leader-status --configmap custom -n ns' "$SYNCERCTL_BIN.called" || return 1
      chmod -x "$SYNCERCTL_BIN"
      expect_rc 1 pod0_dcs_uninitialized_bootstrap_allowed
    }

    It "honors name and namespace precedence and never probes with missing arguments"
      When call check_arguments
      The status should be success
    End

    Describe "default pod-0 primary publication"
      setup_publication() {
        eval "$(entrypoint_function publish_default_pod0_primary)"
        eval "$(entrypoint_function pod0_dcs_bootstrap_grace_active)"
        POD_INDEX=0
        POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
        SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=17
        now=100
        events=""
      }
      BeforeEach "setup_publication"

      date() { echo "$now"; }
      local_primary_role_published() { return 0; }
      syncer_dcs_leader_configmap_absent() { return 0; }
      expose_sql_listener_for_primary_role() {
        events="$events$1:$POD0_DCS_BOOTSTRAP_GRACE_UNTIL"
        return "$publish_rc"
      }
      mark_replication_ready() {
        events="$events ready:$POD0_DCS_BOOTSTRAP_GRACE_UNTIL"
        # Time spent publishing must not consume the grace period.
        now=120
      }
      mark_replication_pending() {
        events="$events pending:$POD0_DCS_BOOTSTRAP_GRACE_UNTIL"
      }

      check_publication() {
        expect_rc 1 pod0_dcs_bootstrap_grace_active || return 1
        publish_default_pod0_primary || return 1
        expect_rc "$expected_grace_rc" pod0_dcs_bootstrap_grace_active
      }

      It "starts grace from readiness after successful publication"
        publish_rc=0
        expected_grace_rc=0
        When call check_publication
        The status should be success
        The variable events should equal "default-pod0-primary:0 ready:0"
        The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should equal 137
        The output should include "Starting as primary by default"
      End

      It "marks replication pending without starting grace when publication fails"
        publish_rc=1
        expected_grace_rc=1
        When call check_publication
        The status should be success
        The variable events should equal "default-pod0-primary:0 pending:0"
        The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should equal 0
        The output should include "Default pod-0 primary publish failed"
      End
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
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0 expect_replica_lock || return 1
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=100 expect_replica_lock || return 1
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=99 expect_replica_lock || return 1
      POD_INDEX=1 expect_replica_lock || return 1
      PUBLISHED=no expect_replica_lock || return 1
      touch "$DATA_DIR/master.info"
      expect_replica_lock || return 1
      rm -f "$DATA_DIR/master.info"
      [ ! -f "$SYNCERCTL_BIN.called" ] || return 1

      DCS_RC=0 DCS_MESSAGE="Leader is pod-0" expect_replica_lock &&
        DCS_MESSAGE="syncer DCS leader configmap db-mariadb-leader exists but leader is empty." expect_replica_lock &&
        DCS_RC=2 expect_replica_lock &&
        DCS_RC=124 expect_replica_lock &&
        SYNCERCTL_BIN="$DATA_DIR/missing" expect_replica_lock
    }

    It "defers the secondary lock only for a newly published pod-0 with no leader ConfigMap"
      When call check_pod0_grace
      The status should be success
      The output should equal "runtime-secondary-listener-reconcile-defer reason=fresh-pod0-dcs-bootstrap-grace"
      The contents of file "$DATA_DIR/watchdog.log" should include "runtime-secondary-listener-reconcile-defer reason=fresh-pod0-dcs-bootstrap-grace"
    End
  End
End
