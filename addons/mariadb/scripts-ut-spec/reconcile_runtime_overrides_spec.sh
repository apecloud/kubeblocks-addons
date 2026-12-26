# shellcheck shell=sh

Describe "reconcile-runtime-overrides.sh"

  repo_root() {
    printf "%s" "${SHELLSPEC_CWD:?}"
  }

  script_path() {
    printf "%s/addons/mariadb/scripts/reconcile-runtime-overrides.sh" "$(repo_root)"
  }

  setup() {
    tmpdir=$(mktemp -d -t mariadb-reconcile-XXXXXX)
    overrides_dir="${tmpdir}/overrides"
    configmap_dir="${tmpdir}/conf.d"
    export MARIADB_DATADIR="$tmpdir/data"
    mode_dir="$MARIADB_DATADIR/mode-overrides.d"
    unset MARIADB_REPLICATION_MODE MARIADB_MODE_OVERRIDES_DIR
    mkdir -p "$overrides_dir" "$configmap_dir" "$mode_dir"
    MARIADB_RUNTIME_OVERRIDES_DIR="${overrides_dir}"
    MARIADB_CONFIGMAP_PATH="${configmap_dir}/my.cnf"
    export MARIADB_RUNTIME_OVERRIDES_DIR MARIADB_CONFIGMAP_PATH
  }

  cleanup() {
    chmod 0700 "$overrides_dir" "$mode_dir" "$configmap_dir" 2>/dev/null || true
    rm -rf "${tmpdir}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  run_reconcile() {
    # shellcheck disable=SC1090
    __SOURCED__=1 . "$(script_path)"
    reconcile_runtime_overrides
  }

  write_configmap() {
    cat > "${MARIADB_CONFIGMAP_PATH}"
  }

  write_override() {
    param_name="$1"
    param_value="$2"
    printf '[mysqld]\n%s = %s\n' "${param_name}" "${param_value}" > "${overrides_dir}/${param_name}.cnf"
  }

  read_override() {
    param_name="$1"
    awk '
      /^\[/ { next }
      /^[[:space:]]*$/ { next }
      {
        idx = index($0, "=")
        val = substr($0, idx + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
        print val
        exit
      }
    ' "${overrides_dir}/${param_name}.cnf"
  }

  Describe "no override files (no-op)"
    It "returns 0 when overrides dir is empty"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
EOF
      When call run_reconcile
      The status should eq 0
    End
  End

  Describe "required ConfigMap projection"
    Parameters
      missing
      inaccessible
    End

    It "blocks startup and preserves overrides when the projection is $1"
      write_override long_query_time 3
      if [ "$1" = inaccessible ]; then
        printf '[mysqld]\nread_only = OFF\n' > "$MARIADB_CONFIGMAP_PATH"
        chmod 0000 "$configmap_dir"
      fi
      When call run_reconcile
      The status should eq 1
      The stderr should equal "Cannot read MariaDB configuration"
      The contents of file "$overrides_dir/long_query_time.cnf" should equal "$(printf '[mysqld]\nlong_query_time = 3')"
    End
  End

  Describe "override matches ConfigMap (no-op)"
    It "leaves override unchanged when values already match"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
EOF
      write_override "long_query_time" "7"
      When call run_reconcile
      The status should eq 0
      The output should not include "reconcile-runtime-overrides:"
    End
  End

  Describe "stale override reconciled to ConfigMap"
    It "updates override to match ConfigMap value"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
slow_query_log = ON
EOF
      write_override "long_query_time" "3"
      When call run_reconcile
      The status should eq 0
      The output should not include "override '3'"
    End

    It "override file contains the ConfigMap value after reconciliation"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
EOF
      write_override "long_query_time" "3"
      run_reconcile >/dev/null 2>&1
      When call read_override "long_query_time"
      The output should eq "7"
    End
  End

  It "deletes an absent timeout from the user layer only"
    printf '[mysqld]\nslow_query_log = ON\n' > "$MARIADB_CONFIGMAP_PATH"
    write_override rpl_semi_sync_master_timeout 3000
    touch "$mode_dir/rpl_semi_sync_master_timeout.cnf"
    When call run_reconcile
    The status should eq 0
    The path "$overrides_dir/rpl_semi_sync_master_timeout.cnf" should not be exist
    The path "$mode_dir/rpl_semi_sync_master_timeout.cnf" should be exist
  End

  Describe "multiple overrides with mixed match/mismatch"
    It "reconciles only mismatched overrides"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
slow_query_log = ON
wait_timeout = 90
EOF
      write_override "long_query_time" "3"
      write_override "slow_query_log" "ON"
      write_override "wait_timeout" "60"
      write_override "rpl_semi_sync_master_enabled" "ON"
      When call run_reconcile
      The status should eq 0
      The contents of file "$overrides_dir/long_query_time.cnf" should include "long_query_time = 7"
      The contents of file "$overrides_dir/wait_timeout.cnf" should include "wait_timeout = 90"
      The contents of file "$overrides_dir/slow_query_log.cnf" should include "slow_query_log = ON"
      The path "$overrides_dir/rpl_semi_sync_master_enabled.cnf" should not be exist
    End

    It "file values are correct after mixed reconciliation"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
slow_query_log = ON
wait_timeout = 90
EOF
      write_override "long_query_time" "3"
      write_override "slow_query_log" "ON"
      write_override "wait_timeout" "60"
      write_override "rpl_semi_sync_master_enabled" "ON"
      run_reconcile >/dev/null 2>&1
      When call read_override "long_query_time"
      The output should eq "7"
    End

  End

  Describe "overrides dir missing"
    It "returns 1 when overrides dir does not exist"
      rmdir "${overrides_dir}"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 7
EOF
      When call run_reconcile
      The status should eq 1
      The error should include "overrides dir"
    End
  End

  Describe "ConfigMap with hyphenated param name"
    It "normalizes hyphens to underscores for matching"
      write_configmap <<'EOF'
[mysqld]
innodb-lock-wait-timeout = 30
EOF
      write_override "innodb_lock_wait_timeout" "50"
      run_reconcile >/dev/null 2>&1
      When call read_override "innodb_lock_wait_timeout"
      The output should eq "30"
    End
  End

  Describe "ConfigMap last-value-wins"
    It "uses the last occurrence when param appears multiple times"
      write_configmap <<'EOF'
[mysqld]
long_query_time = 3
long_query_time = 7
EOF
      write_override "long_query_time" "3"
      run_reconcile >/dev/null 2>&1
      When call read_override "long_query_time"
      The output should eq "7"
    End
  End

  Describe "empty values"
    Parameters
      bare ""
      double-quotes '""'
      single-quotes "''"
    End

    It "persists an empty value ($1) even after a non-empty value"
      write_override init_connect old
      printf '[mysqld]\ninit_connect = old\ninit_connect = %s\n' "$2" > "$MARIADB_CONFIGMAP_PATH"
      When call run_reconcile
      The status should equal 0
      The contents of file "$overrides_dir/init_connect.cnf" should equal "$(printf '[mysqld]\ninit_connect = ')"
    End
  End

  Describe "fence conflicts"
    Parameters
      semisync rpl_semi_sync_master_enabled=off
      semisync rpl_semi_sync_slave_enabled=0
      async rpl_semi_sync_master_enabled=TrUe
      async rpl_semi_sync_slave_enabled=SecretToken2026
      unset read-only=SecretToken2026
      semisync read_only=
      async read_only
    End

    It "rejects $2 before touching overrides and recovers after a corrected projection"
      export MARIADB_REPLICATION_MODE="$1"
      if [ "$1" = unset ]; then unset MARIADB_REPLICATION_MODE; fi
      write_override long_query_time 2
      printf '[mysqld]\n%s\n' "$2" > "$MARIADB_CONFIGMAP_PATH"
      recover_projection() {
        run_reconcile && return 10
        [ "$?" -eq 1 ] && [ -f "$overrides_dir/long_query_time.cnf" ] || return 11
        printf '[mysqld]\nlong_query_time=4\n' > "$MARIADB_CONFIGMAP_PATH"
        run_reconcile
      }
      When call recover_projection
      The status should equal 0
      The stderr should be present
      The stderr should not include "SecretToken2026"
      The contents of file "$overrides_dir/long_query_time.cnf" should include "long_query_time = 4"
    End
  End

  It "rejects an invalid mode even with no runtime overrides"
    export MARIADB_REPLICATION_MODE=SecretToken2026
    printf '[mysqld]\n' > "$MARIADB_CONFIGMAP_PATH"
    When call run_reconcile
    The status should equal 1
    The stderr should be present
    The stderr should not include "SecretToken2026"
  End

  Describe "mode-managed switches"
    Parameters
      semisync True 1
      async 0 off
    End

    It "removes matching or omitted managed switches under $1"
      export MARIADB_REPLICATION_MODE="$1"
      printf '[mysqld]\nrpl-semi-sync-master-enabled = %s\n' "$2" > "$MARIADB_CONFIGMAP_PATH"
      write_override rpl_semi_sync_master_enabled "$3"
      write_override rpl_semi_sync_slave_enabled ON
      When call run_reconcile
      The status should equal 0
      The path "$overrides_dir/rpl_semi_sync_master_enabled.cnf" should not be exist
      The path "$overrides_dir/rpl_semi_sync_slave_enabled.cnf" should not be exist
    End
  End

  Describe "mode precedence"
    Parameters
      semisync rpl_semi_sync_master_timeout 25000
      unset rpl_semi_sync_slave_enabled ON
    End

    It "uses MARIADB_DATADIR and materializes $2 above a mode default"
      unset MARIADB_RUNTIME_OVERRIDES_DIR
      export MARIADB_REPLICATION_MODE="$1"
      if [ "$1" = unset ]; then unset MARIADB_REPLICATION_MODE; fi
      mkdir -p "$MARIADB_DATADIR/runtime-overrides.d"
      printf 'baseline\n' > "$mode_dir/$2.cnf"
      printf '[mysqld]\n%s = %s\n' "$2" "$3" > "$MARIADB_CONFIGMAP_PATH"
      When call run_reconcile
      The status should equal 0
      The contents of file "$MARIADB_DATADIR/runtime-overrides.d/$2.cnf" should include "$2 = $3"
      The contents of file "$mode_dir/$2.cnf" should equal "baseline"
    End
  End

  Describe "directory access"
    Parameters
      0000
      0555
    End

    It "fails on inaccessible overrides ($1) even when the glob cannot expand"
      write_override long_query_time 2
      printf '[mysqld]\nlong_query_time=4\n' > "$MARIADB_CONFIGMAP_PATH"
      chmod "$1" "$overrides_dir"
      When call run_reconcile
      The status should equal 1
      The stderr should be present
    End
  End

  It "fails on unreadable config without deleting any override"
    write_override long_query_time 2
    touch "$MARIADB_CONFIGMAP_PATH"
    chmod 0000 "$MARIADB_CONFIGMAP_PATH"
    When call run_reconcile
    The status should equal 1
    The stderr should be present
    The path "$overrides_dir/long_query_time.cnf" should be exist
  End

  It "preserves the old override if comparison encounters an IO error"
    write_override long_query_time 2
    printf '[mysqld]\nlong_query_time=4\n' > "$MARIADB_CONFIGMAP_PATH"
    cmp() { return 2; }
    When call run_reconcile
    The status should equal 1
    The contents of file "$overrides_dir/long_query_time.cnf" should include "long_query_time = 2"
  End

  It "does not allow a directory to swallow an atomic rename"
    mkdir "$overrides_dir/long_query_time.cnf"
    printf '[mysqld]\nlong_query_time=4\n' > "$MARIADB_CONFIGMAP_PATH"
    When call run_reconcile
    The status should equal 1
    The stderr should be present
  End

  Describe "script mount check"
    It "configmap-scripts-replication.yaml includes reconcile-runtime-overrides.sh"
      configmap_path() {
        printf "%s/addons/mariadb/templates/configmap-scripts-replication.yaml" "$(repo_root)"
      }
      When call grep -c 'reconcile-runtime-overrides.sh' "$(configmap_path)"
      The output should eq "2"
    End

    Describe "startup gate"
      Parameters
        missing
        nonzero
      End

      It "blocks bootstrap when reconcile is $1"
        if [ "$1" = nonzero ]; then
          printf 'exit 5\n' > "$tmpdir/reconcile-runtime-overrides.sh"
        fi
        # Run just the startup gate, using an isolated script mount.
        sed -n '/^# Reconcile runtime override/,/^# Start local-only/p' \
          "$(repo_root)/addons/mariadb/scripts/replication-entrypoint.sh" |
          sed "s|/scripts/|$tmpdir/|g" > "$tmpdir/gate.sh"
        When run bash "$tmpdir/gate.sh"
        The status should equal 1
        The stderr should be present
      End
    End
  End
End
