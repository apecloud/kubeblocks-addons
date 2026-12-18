# shellcheck shell=bash

Describe "MariaDB replication startup and SQL listener"
  CHART="${SHELLSPEC_CWD:?}/addons/mariadb"
  ENTRYPOINT="$CHART/scripts/replication-entrypoint.sh"

  # Never source the complete entrypoint. Its top-level code starts MariaDB.
  entrypoint_function() {
    awk -v signature="$1() {" '
      $0 == signature { inside = 1 }
      inside { print }
      inside && /^}$/ { exit }
    ' "$ENTRYPOINT"
  }

  load_functions() {
    local name body
    for name in "$@"; do
      body=$(entrypoint_function "$name")
      [ -n "$body" ] || return 1
      eval "$body"
    done
  }

  setup() { DATA_DIR=$(mktemp -d); }
  cleanup() { rm -rf "${DATA_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"
  prestop_watchdog_log() { echo "$*" >> "$DATA_DIR/watchdog.log"; }

  Describe "startup when the primary service routes to this pod"
    query_local_syncer_role() { echo "$ROLE"; }
    check_role_matrix() {
      load_functions startup_self_primary_confirmed || return 1
      ROLE=primary startup_self_primary_confirmed || return 1
      ROLE=secondary startup_self_primary_confirmed && return 1
      ROLE="" startup_self_primary_confirmed && return 1
      touch "$DATA_DIR/master.info"
      ROLE=primary startup_self_primary_confirmed && return 1
      ROLE=secondary startup_self_primary_confirmed && return 1
      ROLE="" startup_self_primary_confirmed && return 1
      return 0
    }

    It "requires a primary decision and no master.info"
      When call check_role_matrix
      The status should be success
    End

    self_route_guard() {
      awk '
        $0 == "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then" { branch = NR }
        branch && /if startup_self_primary_confirmed; then/ { guard = NR }
        branch && /expose_sql_listener_for_primary_role "primary-service-route"/ { publish = NR }
        branch && /^  elif .*syncer_dcs_leader_configmap_absent/ { bootstrap = NR }
        branch && /^elif / { exit }
        END { exit !(branch && branch < guard && guard < publish && publish < bootstrap) }
      ' "$ENTRYPOINT"
    }

    It "checks the startup role inside the first branch before publishing"
      When call self_route_guard
      The status should be success
    End

    run_self_route() {
      local PRIMARY_SID=1 SERVICE_ID=1 POD_INDEX="$1" ROLE="$2" dcs="$3" publish_rc="${4:-0}"
      local SYNCER_PRIMARY_BOOTSTRAP_GRACE_SECONDS=45
      HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
      POD0_DCS_BOOTSTRAP_GRACE_UNTIL=0
      load_functions startup_self_primary_confirmed publish_default_pod0_primary \
        mark_replication_ready mark_replication_pending open_ha_startup_gate || return 1
      date() { echo 100; }
      syncer_dcs_leader_configmap_absent() { [ "$dcs" = absent ]; }
      expose_sql_listener_for_primary_role() { echo "$1" > "$DATA_DIR/expose"; return "$publish_rc"; }
      eval "$(awk '
        $0 == "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then" { branch = 1 }
        branch && /^elif / { print "fi"; exit }
        branch { print }
      ' "$ENTRYPOINT")"
    }

    It "publishes a confirmed primary without starting grace"
      When call run_self_route 1 primary present
      The status should be success
      The output should include "Starting as primary"
      The contents of file "$DATA_DIR/expose" should equal "primary-service-route"
      The path "$DATA_DIR/.replication-ready" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "starts pod-0 grace only after the default primary is published"
      When call run_self_route 0 secondary absent
      The status should be success
      The output should include "Starting as primary by default"
      The contents of file "$DATA_DIR/expose" should equal "default-pod0-primary"
      The path "$DATA_DIR/.replication-ready" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 145
    End

    It "leaves pod-0 pending without grace on a failed default publish"
      When call run_self_route 0 secondary absent 1
      The status should be success
      The output should include "Default pod-0 primary publish failed"
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "keeps pod-0 pending if absence of the DCS ConfigMap is not confirmed"
      When call run_self_route 0 secondary present
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The contents of file "$DATA_DIR/watchdog.log" should include "startup-self-route-unconfirmed"
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The variable POD0_DCS_BOOTSTRAP_GRACE_UNTIL should eq 0
    End

    It "never bootstraps a replica with master.info"
      touch "$DATA_DIR/master.info"
      When call run_self_route 0 primary absent
      The status should be success
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
    End

    It "does not let another pod bootstrap even with no DCS ConfigMap"
      When call run_self_route 1 "" absent
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
    End

    It "opens the HA gate but keeps a former primary pending when master.info is absent"
      When call run_self_route 1 "" present
      The status should be success
      The output should equal "ha-startup-gate-open reason=self-route-former-primary"
      The file "$HA_STARTUP_GATE_FILE" should be exist
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End

    It "leaves the HA gate to the schema watcher on an unconfirmed replica with master.info"
      touch "$DATA_DIR/master.info"
      When call run_self_route 1 "" present
      The status should be success
      The output should equal ""
      The path "$HA_STARTUP_GATE_FILE" should not be exist
      The path "$DATA_DIR/expose" should not be exist
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End

  Describe "first initialization"
    prepare_hook() {
      load_functions install_priv_hardening_initdb_hook sql_quote || return 1
      eval "$(grep '^CMPD_SECONDARY_FENCE_GRANT_BODY=' "$ENTRYPOINT")"
      KB_PRIV_HARDEN_INITDB_DIR="$DATA_DIR/initdb"
      PRIV_HARDENED_MARKER="$DATA_DIR/.kb-priv-hardened"
      SOCK="$DATA_DIR/test.sock"
      hook="$KB_PRIV_HARDEN_INITDB_DIR/00-kb-priv-hardening.sh"
      export MARIADB_ROOT_PASSWORD="test-initdb-password"
      cat > "$DATA_DIR/mariadb" <<'EOF'
#!/bin/sh
[ "$1" = -S ] && [ "$2" = "$KB_PRIV_HARDEN_SOCKET" ] && [ "$3" = -u ] &&
  [ "$4" = root ] && [ "$5" = "-p$MARIADB_ROOT_PASSWORD" ] || exit 2
[ ! -e "$KB_PRIV_HARDEN_MARKER" ] || exit 3
cat > "$KB_PRIV_HARDEN_MARKER.sql"
exit "${SQL_RC:-0}"
EOF
      chmod +x "$DATA_DIR/mariadb"
      install_priv_hardening_initdb_hook
    }
    BeforeEach "prepare_hook"

    check_hook() {
      local host="a'b\\%" escaped sql="$PRIV_HARDENED_MARKER.sql"
      [ -x "$hook" ] && [ "$KB_PRIV_HARDEN_SOCKET" = "$SOCK" ] || return 1
      if grep -qF "$MARIADB_ROOT_PASSWORD" "$hook"; then return 1; fi
      bash -n "$hook" || return 1
      PATH="$DATA_DIR:$PATH" MARIADB_ROOT_HOST="$host" "$hook" || return 1
      escaped=$(sql_quote "$host")
      grep -qF "REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'root'@'$escaped';" "$sql" &&
        grep -qF "GRANT $CMPD_SECONDARY_FENCE_GRANT_BODY ON *.* TO 'root'@'$escaped';" "$sql" &&
        awk '
          /SET SESSION sql_log_bin=0;/ { off = NR }
          /REVOKE ALL/ { revoke = NR }
          /GRANT .* ON/ { grant = NR }
          /FLUSH PRIVILEGES;/ { flush = NR }
          /SET SESSION sql_log_bin=1;/ { on = NR }
          END { exit !(off && off < revoke && revoke < grant && grant < flush && flush < on) }
        ' "$sql"
    }

    It "runs the socket-only grant change before marking the datadir, with no embedded password"
      When call check_hook
      The status should be success
      The file "$PRIV_HARDENED_MARKER" should be exist
    End

    fail_hook_sql() { PATH="$DATA_DIR:$PATH" MARIADB_ROOT_HOST=% SQL_RC=4 "$hook"; }
    It "does not mark a failed SQL grant"
      When call fail_hook_sql
      The status should equal 4
      The path "$PRIV_HARDENED_MARKER" should not be exist
    End

    check_local_hosts() {
      local host
      for host in localhost 127.0.0.1 ::1; do
        PATH="$DATA_DIR:$PATH" MARIADB_ROOT_HOST="$host" "$hook" || return 1
        [ -f "$PRIV_HARDENED_MARKER" ] && [ ! -e "$PRIV_HARDENED_MARKER.sql" ] || return 1
        rm "$PRIV_HARDENED_MARKER"
      done
    }
    It "marks local-only root hosts without running SQL"
      When call check_local_hosts
      The status should be success
    End
  End

  Describe "grant verification"
    grant_query() {
      [ "$1" = -e ] && [ "$2" = "SHOW GRANTS FOR 'root'@'%';" ] || return 2
      printf '%s\n' "$GRANTS"
      return "${QUERY_RC:-0}"
    }

    check_grants() {
      load_functions remote_root_has_no_bypass_privileges sql_quote || return 1
      local INTERNAL_LOCAL=(grant_query) MARIADB_ROOT_USER=root MARIADB_ROOT_HOST=% grant
      local db_grant='GRANT ALL PRIVILEGES ON `super_db`.* TO root@%'
      GRANTS="GRANT SELECT ON *.* TO root@%
$db_grant" remote_root_has_no_bypass_privileges || return 1
      for grant in 'ALL PRIVILEGES' SUPER 'READ_ONLY ADMIN'; do
        GRANTS="GRANT $grant ON *.* TO root@%" remote_root_has_no_bypass_privileges && return 1
      done
      GRANTS="$db_grant" remote_root_has_no_bypass_privileges && return 1
      GRANTS="" remote_root_has_no_bypass_privileges && return 1
      QUERY_RC=1 GRANTS="GRANT SELECT ON *.* TO root@%" remote_root_has_no_bypass_privileges && return 1
      MARIADB_ROOT_HOST=localhost QUERY_RC=1 remote_root_has_no_bypass_privileges
    }
    It "rejects missing or unsafe global grants and ignores database-level grants"
      When call check_grants
      The status should be success
    End
  End

  Describe "offline hardening of existing datadirs"
    prepare_fallback() {
      PRIV_HARDENED_MARKER="$DATA_DIR/.kb-priv-hardened"
      load_functions harden_existing_datadir_offline_once refuse_restart_after_prestop
    }
    BeforeEach "prepare_fallback"
    start_mariadbd_process() { echo "start $*" >> "$DATA_DIR/events"; }
    wait_for_mariadb_local() { [ "$FAIL" != connect ]; }
    wait() { return 7; }
    wait_for_internal_local_admin() { echo "admin $1" >> "$DATA_DIR/events"; }
    lock_remote_root_writes() { [ "$FAIL" != remote ]; }
    lock_local_root_writes() { [ "$FAIL" != local ]; }
    remote_root_has_no_bypass_privileges() { [ "$FAIL" != grants ]; }
    harden_restored_remote_roots() { :; }
    chown() { [ "$*" = "mysql:mysql $PRIV_HARDENED_MARKER" ] && [ "$FAIL" != chown ]; }
    stop_mariadbd_process() {
      echo "stop $1" >> "$DATA_DIR/events"
      if [ "$FAIL" = prestop ]; then touch "$DATA_DIR/.prestop-fence-started"; fi
    }
    sleep() { [ "$1" = 3600 ] && exit 8; exit 9; }

    skip_fallback() {
      harden_existing_datadir_offline_once || return 1
      mkdir "$DATA_DIR/mysql"
      touch "$PRIV_HARDENED_MARKER"
      harden_existing_datadir_offline_once
    }
    It "skips an empty datadir and an already hardened one"
      When call skip_fallback
      The status should be success
      The path "$DATA_DIR/events" should not be exist
    End

    harden_twice() {
      mkdir "$DATA_DIR/mysql"
      harden_existing_datadir_offline_once || return 1
      harden_existing_datadir_offline_once
    }
    It "uses one offline start, marks the datadir and stops once"
      When call harden_twice
      The status should be success
      The file "$PRIV_HARDENED_MARKER" should be exist
      The contents of file "$DATA_DIR/events" should equal "start skip-networking priv-hardening-fallback
admin priv-hardening-fallback
stop priv-hardening-fallback"
      The contents of file "$DATA_DIR/watchdog.log" should include "priv-hardening-fallback-complete"
    End

    failed_fallback() {
      local FAIL="$1"
      mkdir "$DATA_DIR/mysql"
      harden_existing_datadir_offline_once
      echo "unexpected network start"
    }
    Context "when hardening fails"
      Parameters
        remote
        local
        grants
        chown
      End
      It "stops before exposing an unverified datadir on $1 failure"
        When run failed_fallback "$1"
        The status should equal 1
        The output should be blank
        The path "$PRIV_HARDENED_MARKER" should not be exist
        The contents of file "$DATA_DIR/events" should include "stop priv-hardening-fallback"
        The contents of file "$DATA_DIR/watchdog.log" should include "priv-hardening-fallback-failed"
      End
    End

    It "propagates the process status if the offline socket never becomes ready"
      When run failed_fallback connect
      The status should equal 7
      The output should be blank
      The path "$PRIV_HARDENED_MARKER" should not be exist
    End

    It "refuses the network start if preStop intervenes during the offline start"
      When run failed_fallback prestop
      The status should equal 8
      The output should include "refusing to restart"
      The path "$DATA_DIR/.replication-pending" should be exist
      The contents of file "$DATA_DIR/log/startup-fence.log" should include "refuse-restart-after-prestop"
    End

    Context "when a restored backup has additional remote root accounts"
      restored_sql() {
        local sql="${!#}" host
        case "$sql" in
          *"FROM mysql.user"*)
            [ "$FAIL" != inventory ] || return 1
            [[ "$sql" = *"User = 'root'"* && "$sql" = *"'localhost', '127.0.0.1', '::1'"* ]] || return 2
            printf '@%%\n@192.168.%%\n' ;;
          *"REVOKE ALL PRIVILEGES"*)
            for host in % 10.% 192.168.%; do
              [[ "$sql" = *"FROM 'root'@'$host';"* ]] || continue
              [ "$FAIL" != revoke ] || return 1
              [[ "$sql" = *"SET SESSION sql_log_bin=0;"*"REVOKE ALL PRIVILEGES, GRANT OPTION"*"GRANT $CMPD_SECONDARY_FENCE_GRANT_BODY ON *.* TO 'root'@'$host';"*"FLUSH PRIVILEGES;"*"SET SESSION sql_log_bin=1;"* ]] || return 2
              touch "$DATA_DIR/locked-$host"
              return 0
            done
            return 2 ;;
          "SHOW GRANTS FOR "*)
            for host in % 10.% 192.168.%; do
              [ "$sql" = "SHOW GRANTS FOR 'root'@'$host';" ] || continue
              touch "$DATA_DIR/checked-$host"
              if [ ! -f "$DATA_DIR/locked-$host" ] || { [ "$FAIL" = leftover ] && [ "$host" = % ]; }; then
                echo "GRANT ALL PRIVILEGES ON *.* TO 'root'@'$host'"
              else
                echo "GRANT SELECT ON *.* TO 'root'@'$host'"
              fi
              return 0
            done
            return 2 ;;
          *) return 2 ;;
        esac
      }
      restore_with_host() {
        local MARIADB_ROOT_USER=root MARIADB_ROOT_HOST="$1" FAIL="$2"
        local INTERNAL_LOCAL=(restored_sql)
        eval "$(grep '^CMPD_SECONDARY_FENCE_GRANT_BODY=' "$ENTRYPOINT")"
        load_functions sql_quote lock_remote_root_writes set_remote_root_account_state \
          remote_root_has_no_bypass_privileges harden_restored_remote_roots || return 2
        grant_optional_remote_root_privileges() { :; }
        mkdir "$DATA_DIR/mysql"
        harden_existing_datadir_offline_once
      }
      Context "when locking and verification succeed"
        Parameters
          localhost
          10.%
        End
        It "locks and verifies the old wildcard and subnet accounts with rootHost=$1"
          When run restore_with_host "$1"
          The status should be success
          The path "$DATA_DIR/locked-%" should be exist
          The path "$DATA_DIR/checked-%" should be exist
          The path "$DATA_DIR/locked-192.168.%" should be exist
          The path "$DATA_DIR/checked-192.168.%" should be exist
          The file "$PRIV_HARDENED_MARKER" should be exist
        End
      End
      It "also verifies the configured remote account"
        When run restore_with_host 10.%
        The status should be success
        The path "$DATA_DIR/locked-10.%" should be exist
        The path "$DATA_DIR/checked-10.%" should be exist
      End
      Context "when an account cannot be hardened"
        Parameters
          inventory
          revoke
          leftover
        End
        It "stops without a marker on $1 failure"
          When run restore_with_host localhost "$1"
          The status should equal 1
          The path "$PRIV_HARDENED_MARKER" should not be exist
          The contents of file "$DATA_DIR/events" should include "stop priv-hardening-fallback"
        End
      End
    End

    Context "when the offline admin cannot become ready"
      run_admin_wait() {
        local MARIADB_PID=1234 MARIADB_PRIV_HARDEN_ADMIN_TIMEOUT_SECONDS=4 clock_now=100
        local dead_after="$1"
        load_functions wait_for_internal_local_admin || return 2
        date() { echo "$clock_now"; }
        kill() { [ "$*" = "-0 1234" ] && [ "$clock_now" -lt "$dead_after" ]; }
        ensure_internal_local_admin() { echo "probe $clock_now" >> "$DATA_DIR/events"; return 1; }
        mark_replication_pending() { :; }
        set_fail_closed_read_only() { :; }
        sleep() {
          clock_now=$((clock_now + $1))
          [ "$clock_now" -le 106 ] || exit 9
        }
        mkdir "$DATA_DIR/mysql"
        harden_existing_datadir_offline_once
        echo "unexpected network start"
      }
      It "bounds retries on a live process and fails closed when the deadline expires"
        When run run_admin_wait 200
        The status should equal 1
        The output should be blank
        The contents of file "$DATA_DIR/events" should equal "start skip-networking priv-hardening-fallback
probe 100
probe 102
stop priv-hardening-fallback"
        The contents of file "$DATA_DIR/watchdog.log" should include "reason=timeout"
        The path "$PRIV_HARDENED_MARKER" should not be exist
      End
      It "detects mariadbd exiting between attempts before the deadline"
        When run run_admin_wait 102
        The status should equal 1
        The output should be blank
        The contents of file "$DATA_DIR/events" should equal "start skip-networking priv-hardening-fallback
probe 100
stop priv-hardening-fallback"
        The contents of file "$DATA_DIR/watchdog.log" should include "reason=mariadbd-exited"
        The path "$PRIV_HARDENED_MARKER" should not be exist
      End
    End

    normal_admin_wait() {
      local MARIADB_PRIV_HARDEN_ADMIN_TIMEOUT_SECONDS=1 clock_now=100
      load_functions wait_for_internal_local_admin || return 2
      date() { echo "$clock_now"; }
      kill() { return 1; }
      sleep() { clock_now=$((clock_now + $1)); [ "$clock_now" -le 102 ] || exit 9; }
      ensure_internal_local_admin() { [ "$clock_now" -eq 102 ]; }
      probe_internal_local_admin() { :; }
      internal_local_admin_has_required_privileges() { :; }
      mark_replication_pending() { :; }
      set_fail_closed_read_only() { :; }
      wait_for_internal_local_admin startup-before-role-decision
    }
    It "keeps normal startup independent of the offline process check and deadline"
      When run normal_admin_wait
      The status should be success
      The contents of file "$DATA_DIR/watchdog.log" should include "internal-local-admin-ready label=startup-before-role-decision elapsed=2s"
    End
  End

  check_launch_flags() {
    local SERVICE_ID=1 POD_NAME=test
    load_functions start_mariadbd_process || return 1
    docker-entrypoint.sh() { printf '%s\n' "$@" > "$DATA_DIR/argv"; }
    prestop_fence_watchdog() { :; }
    start_mariadbd_process "$1" test
    wait "$MARIADB_PID" && wait "$PRESTOP_WATCHDOG_PID" || return 1
    awk -v flag="$2" -v loader="--defaults-extra-file=$DATA_DIR/runtime-overrides.cnf" '
      NR == 1 && $0 == "mariadbd" { cmd = 1 }
      NR == 2 && $0 == loader { first = 1 }
      /^--skip-networking|^--bind-address=/ { net++ }
      /^--read-only=ON$/ { ro = 1 }
      /^--skip-slave-start=ON$/ { skip = 1 }
      END { exit !(cmd && first && ro && skip && net == 1 && $0 == flag) }
    ' "$DATA_DIR/argv"
  }
  It "runs the fallback with only a socket and honors the defaults file first"
    When call check_launch_flags skip-networking --skip-networking
    The status should be success
  End
  It "keeps the explicit bind address for network starts"
    When call check_launch_flags 0.0.0.0 --bind-address=0.0.0.0
    The status should be success
  End

  restore_resets_marker() {
    awk '
      /mariadb-backup --copy-back/ { copy = NR }
      index($0, "&& rm -f ${DATA_DIR}/.kb-priv-hardened") { clear = NR }
      END { exit !(copy && clear == copy + 1) }
    ' "$CHART/templates/actionset.yaml"
  }
  It "invalidates the PVC marker immediately after backup copy-back"
    When call restore_resets_marker
    The status should be success
  End

  single_phase_startup_order() {
    awk '
      /^install_priv_hardening_initdb_hook / { hook = NR }
      index($0, "[ -d \"${DATA_DIR}/mysql\" ] || rm -f \"${PRIV_HARDENED_MARKER}\"") { clear = NR }
      /^harden_existing_datadir_offline_once$/ { fallback = NR }
      /start_mariadbd_process "127\.0\.0\.1"/ { loopback++ }
      /start_mariadbd_process "0\.0\.0\.0"/ { starts++ }
      /^start_mariadbd_process "0\.0\.0\.0" "single-phase"$/ { start = NR }
      /^wait_for_internal_local_admin "startup-before-role-decision"$/ { admin = NR }
      END { exit !(hook && hook < clear && clear < fallback && fallback < start &&
                   start < admin && starts == 1 && !loopback) }
    ' "$ENTRYPOINT"
  }
  It "prepares privileges before the only network start and role decision"
    When call single_phase_startup_order
    The status should be success
  End

  Describe "listener publication"
    prepare_publish() {
      HA_STARTUP_GATE_FILE="$DATA_DIR/.syncer-ha-ready"
      load_functions expose_sql_listener_for_safe_role expose_sql_listener_for_primary_role \
        mark_replication_pending cleanup_replica_publish_once open_ha_startup_gate || return 1
      eval "$(grep '^REPLICA_PUBLISH_CLEANUP_DONE=' "$ENTRYPOINT")"
      [ "$REPLICA_PUBLISH_CLEANUP_DONE" = false ] || return 1
      LOCAL=(record_sql)
    }
    BeforeEach "prepare_publish"
    stop_mariadbd_process() { echo stop >> "$DATA_DIR/events"; }
    start_mariadbd_process() { echo start >> "$DATA_DIR/events"; }
    wait_for_mariadb_local() { :; }
    record_sql() { echo "$2" >> "$DATA_DIR/events"; }
    mariadbd_listen_on_all_interfaces() {
      echo listener >> "$DATA_DIR/events"
      [ "$LISTENER" = up ]
    }
    set_primary_read_write() { echo unlock >> "$DATA_DIR/events"; }
    reset_semisync_master_ack_receiver_if_enabled() { :; }
    ensure_semisync_primary_role() { :; }
    set_fail_closed_read_only() { :; }
    lock_local_root_writes() { :; }
    kill_external_connections_for_replica_publish() {
      if [ -f "$DATA_DIR/.sql-listener-ready" ]; then echo marker >> "$DATA_DIR/events"; fi
      echo cleanup >> "$DATA_DIR/events"
    }

    no_listener_restart() {
      local role body
      for role in safe primary; do
        body=$(entrypoint_function "expose_sql_listener_for_${role}_role")
        [ -n "$body" ] || return 1
        if grep -Eq '(stop|start)_mariadbd_process' <<< "$body"; then return 1; fi
      done
    }
    It "never restarts mariadbd on either role path"
      When call no_listener_restart
      The status should be success
    End

    Context "when no wildcard listener is available"
      Parameters
        safe ""
        primary "ha-startup-gate-open reason=primary-path-test"
      End
      It "keeps $1 pending without resetting replication, unlocking or publishing"
        LISTENER=down
        When call "expose_sql_listener_for_${1}_role" test
        The status should equal 1
        The output should equal "$2"
        The contents of file "$DATA_DIR/events" should equal "listener"
        The contents of file "$DATA_DIR/watchdog.log" should include "step=listener-check rc=1 fail_closed=true"
        The path "$DATA_DIR/.sql-listener-ready" should not be exist
        The path "$DATA_DIR/.replication-pending" should be exist
      End
    End

    publish_twice() {
      local LISTENER=up
      "expose_sql_listener_for_${1}_role" test || return 1
      [ -f "$DATA_DIR/.sql-listener-ready" ] || return 1
      "expose_sql_listener_for_${1}_role" test
    }
    It "checks the listener before resetting replication and enabling writes on both primary paths"
      When call publish_twice primary
      The status should be success
      The output should equal "ha-startup-gate-open reason=primary-path-test"
      The contents of file "$DATA_DIR/events" should equal "listener
STOP SLAVE; RESET SLAVE ALL;
unlock
listener
STOP SLAVE; RESET SLAVE ALL;
unlock"
    End

    It "disconnects clients before publishing a replica once and skips cleanup on the fast path"
      When call publish_twice safe
      The status should be success
      The contents of file "$DATA_DIR/events" should equal "listener
cleanup
listener"
    End

    heal_before_publish() {
      touch "$DATA_DIR/master.info" "$DATA_DIR/.replication-pending"
      (
        local __SOURCED__=yes MARIADB_DATADIR="$DATA_DIR"
        . "$CHART/scripts/replication-roleprobe.sh"
        db_ready() { :; }
        secondary_replication_ready() { :; }
        mariadbd_listen_on_all_interfaces() { :; }
        reaper_audit_log() { :; }
        attempt_marker_self_heal
      ) || return 1
      [ -f "$DATA_DIR/.sql-listener-ready" ] && [ ! -e "$DATA_DIR/.replication-pending" ] || return 1
      publish_twice safe
    }
    It "disconnects clients exactly once when roleProbe heals the listener marker before publication"
      When call heal_before_publish
      The status should be success
      The stderr should include "marker self-heal"
      The contents of file "$DATA_DIR/events" should equal "listener
marker
cleanup
listener"
      The path "$DATA_DIR/.replication-ready" should be exist
      The path "$DATA_DIR/.replication-pending" should not be exist
    End

    fail_then_publish() {
      local LISTENER=up
      lock_local_root_writes() { return 1; }
      expose_sql_listener_for_safe_role blocked && return 1
      lock_local_root_writes() { :; }
      publish_twice safe
    }
    It "waits for a successful publication before consuming the process cleanup"
      When call fail_then_publish
      The status should be success
      The contents of file "$DATA_DIR/events" should equal "listener
listener
cleanup
listener"
    End
  End

  Describe "replica connection cleanup"
    mock_processlist() {
      case "$2" in
        *"information_schema.PROCESSLIST"*)
          echo "$2" > "$DATA_DIR/query"
          printf '21\n99; SELECT 1\n-1\n31\n42\n'
          return "${QUERY_RC:-0}" ;;
        *) echo "$2" >> "$DATA_DIR/kills"; [ "$2" != "KILL 31;" ] ;;
      esac
    }
    prepare_cleanup() {
      INTERNAL_LOCAL=(mock_processlist)
      load_functions kill_replica_connections kill_external_connections_for_replica_publish \
        kill_binlog_dump_threads_on_replica
    }
    BeforeEach "prepare_cleanup"

    It "targets dump threads and external clients, ignores invalid IDs and continues after a failed KILL"
      When call kill_external_connections_for_replica_publish test
      The status should be success
      The contents of file "$DATA_DIR/query" should include "ID <> CONNECTION_ID() AND (COMMAND LIKE 'Binlog Dump%' OR"
      The contents of file "$DATA_DIR/query" should include "HOST NOT LIKE 'localhost%'"
      The contents of file "$DATA_DIR/query" should include "HOST NOT LIKE '127.0.0.1%'"
      The contents of file "$DATA_DIR/query" should include "HOST NOT LIKE '::1%'"
      The contents of file "$DATA_DIR/query" should include "HOST NOT LIKE '[::1]%'"
      The contents of file "$DATA_DIR/query" should include "HOST <> '' AND USER <> 'system user'"
      The contents of file "$DATA_DIR/kills" should equal "KILL 21;
KILL 31;
KILL 42;"
      The contents of file "$DATA_DIR/watchdog.log" should include "replica-publish-kill count=2"
    End

    It "only selects dump threads on a runtime tick"
      When call kill_binlog_dump_threads_on_replica test
      The status should be success
      The contents of file "$DATA_DIR/query" should include "ID <> CONNECTION_ID() AND (COMMAND LIKE 'Binlog Dump%')"
      The contents of file "$DATA_DIR/query" should not include "HOST"
      The contents of file "$DATA_DIR/kills" should include "KILL 42;"
    End

    It "logs a failed process list query and ignores its partial results"
      QUERY_RC=1
      When call kill_external_connections_for_replica_publish test
      The status should be success
      The path "$DATA_DIR/kills" should not be exist
      The contents of file "$DATA_DIR/watchdog.log" should include "step=processlist rc=1"
    End
  End

  Describe "startup GTID divergence"
    all_startup_holds() {
      awk '
        /^[[:space:]]*if fail_closed_for_gtid_divergence; then$/ {
          branches++
          if (getline > 0 && $1 == "hold_divergence_fail_closed") holds++
        }
        END { exit !(branches == 5 && holds == branches) }
      ' "$ENTRYPOINT"
    }
    It "uses the isolated wait loop at all five startup divergence checks"
      When call all_startup_holds
      The status should be success
    End

    divergent_startup() {
      local MARIADB_PID=1234 ticks=0 HAS_EXISTING_DATA=true
      local PRIMARY_SID=1 SERVICE_ID=2 POD_INDEX=1 SLAVE_STATUS="" LOCAL=(local_sql)
      load_functions fail_closed_for_gtid_divergence gtid_state_is_covered_by \
        mark_replication_pending mark_replication_divergence_pending hold_divergence_fail_closed || return 2
      timeout() { echo 1; }
      mariadb() { echo 2-2-10; }
      local_sql() {
        case "$2" in
          *gtid_binlog_state*) echo 2-2-12 ;;
          "STOP SLAVE;") echo stop-slave >> "$DATA_DIR/events" ;;
          "SHOW SLAVE STATUS;") : ;;
          *) exit 9 ;;
        esac
      }
      set_fail_closed_read_only() { :; }
      lock_local_root_writes() { :; }
      lock_remote_root_writes() { :; }
      persist_gtid_divergence_evidence() { :; }
      kill() { [ "$*" = "-0 1234" ] && [ "$ticks" -lt 2 ]; }
      sleep() { ticks=$((ticks + 1)); [ "$ticks" -le 2 ] || exit 9; }
      wait() { [ "$1" = 1234 ] || exit 9; echo wait >> "$DATA_DIR/events"; }
      kill_binlog_dump_threads_on_replica() {
        [ -f "$DATA_DIR/.replication-divergence-pending" ] || exit 9
        echo dump >> "$DATA_DIR/events"
      }
      configure_replication_from_primary_service_once() { exit 9; }
      expose_sql_listener_for_safe_role() { exit 9; }
      expose_sql_listener_for_primary_role() { exit 9; }
      wait_for_mariadbd_with_role_reconcile() { exit 9; }
      eval "$(awk '
        $0 == "if [ \"${PRIMARY_SID}\" = \"${SERVICE_ID}\" ]; then" { startup = 1 }
        startup { print }
        startup && /^fi$/ { exit }
      ' "$ENTRYPOINT")"
      exit 9
    }
    It "holds a divergent former primary read-only and keeps clearing dumps until the server exits"
      When run divergent_startup
      The status should equal 1
      The output should include "GTID divergence detected"
      The contents of file "$DATA_DIR/events" should equal "stop-slave
dump
dump
wait"
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.replication-divergence-pending" should be exist
      The path "$DATA_DIR/.replication-ready" should not be exist
    End
  End

  Describe "runtime secondary reconciliation"
    secondary_tick() {
      local lock_rc="$1" grace="${2:-no}"
      load_functions reconcile_sql_listener_for_syncer_secondary_once mark_replication_pending || return 1
      query_local_syncer_role() { echo secondary; }
      pod0_dcs_bootstrap_grace_active() { [ "$grace" = yes ]; }
      set_replica_read_only() { echo "lock" >> "$DATA_DIR/events"; return "$lock_rc"; }
      accept_syncer_primary_promotion_from_replica_path() { echo "primary" >> "$DATA_DIR/events"; }
      kill_binlog_dump_threads_on_replica() { echo "kill dump" >> "$DATA_DIR/events"; }
      query_slave_status_verbose() { :; }
      slave_status_is_healthy() { return 1; }
      configure_replication_from_primary_service_once() { echo "follow" >> "$DATA_DIR/events"; return 1; }
      reconcile_sql_listener_for_syncer_secondary_once
    }

    It "clears dump threads on a fenced divergent former primary without master.info or ready markers"
      touch "$DATA_DIR/.replication-pending" "$DATA_DIR/.replication-divergence-pending"
      When call secondary_tick 0
      The status should be success
      The contents of file "$DATA_DIR/events" should equal "lock
kill dump
follow"
      The path "$DATA_DIR/.replication-pending" should be exist
      The path "$DATA_DIR/.sql-listener-ready" should not be exist
      The path "$DATA_DIR/.primary-read-write-ready" should not be exist
    End
    It "does not clear dump threads during promotion"
      When call secondary_tick 2
      The status should be success
      The contents of file "$DATA_DIR/events" should equal "lock
primary"
    End
    It "does not clear dump threads if replica fencing failed"
      When call secondary_tick 1
      The status should equal 1
      The contents of file "$DATA_DIR/events" should equal "lock"
    End
    It "preserves the primary and its dump threads during pod-0 grace"
      When call secondary_tick 0 yes
      The status should be success
      The output should include "fresh-pod0-dcs-bootstrap-grace"
      The path "$DATA_DIR/events" should not be exist
    End
  End
End
