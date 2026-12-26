# shellcheck shell=sh

Describe "MariaDB parameter schema"
  chart_path() {
    printf '%s/addons/mariadb' "$SHELLSPEC_CWD"
  }

  cue_path() {
    printf '%s/config/mariadb-config-constraint.cue' "$(chart_path)"
  }

  effect_scope_path() {
    printf '%s/config/mariadb-config-effect-scope.yaml' "$(chart_path)"
  }

  check_rendered_schemas() {
    rendered=$(helm template mariadb "$(chart_path)" --show-only templates/paramsdef.yaml) || return 1
    printf '%s\n' "$rendered" | awk '
      NR == FNR { cue[++lines] = $0; next }
      /^---$/ { name = ""; next }
      /^  name: / { name = $2 }
      /^  parametersSchema:$/ {
        if ((getline) <= 0 || $0 != "    topLevelKey: MariaDBParameter") exit 1
        if ((getline) <= 0 || $0 != "    cue: |-") exit 1
        for (i = 1; i <= lines; i++) {
          if ((getline) <= 0 || $0 != "      " cue[i]) exit 1
        }
        seen[name]++
      }
      END {
        if (seen["mariadb-standalone-pd"] != 1 ||
            seen["mariadb-replication-pd"] != 1 ||
            seen["mariadb-galera-pd"] != 1) exit 1
      }
    ' "$(cue_path)" -
  }

  It "embeds the generated schema in each rendered ParametersDefinition"
    When call check_rendered_schemas
    The status should be success
  End

  check_structure() {
    awk '
      /^#MariaDBParameter: \{$/ { inside = 1; next }
      inside && /^[[:space:]]+[a-z0-9_]+\?:/ { fields++ }
      inside && /^}$/ { inside = 0; open = (prev ~ /^[[:space:]]+\.\.\.$/) }
      { prev = $0 }
      END { exit !(fields == 236 && open && prev == "[SectionName=_]: #MariaDBParameter") }
    ' "$(cue_path)"
  }

  It "declares 236 optional parameters and binds the open struct to each INI section"
    When call check_structure
    The status should be success
  End

  forbidden_fields() {
    awk '
      /^[[:space:]]*\/\// { next }
      /\[string\][[:space:]]*:[[:space:]]*(_|string)|_\|_/ { print }
      /replicationMode|replicationmode|rpl_semi_sync_master_wait_for_slave_count/ { print }
      /innodb_buffer_pool_instances|innodb_log_files_in_group|innodb_replication_delay/ { print }
      /innodb_stats_sample_pages|innodb_thread_concurrency|innodb_thread_sleep_delay/ { print }
      /innodb_truncated_status_writes|innodb_undo_logs|log_bin_basename|log_error_verbosity/ { print }
      /optimizer_trace_features|optimizer_trace_limit|optimizer_trace_offset|timed_mutexes/ { print }
    ' "$(cue_path)"
  }

  It "has no wildcards, bottom literals, synthetic or excluded parameters"
    When call forbidden_fields
    The status should be success
    The output should equal ""
  End

  check_semisync() {
    for role in master slave; do
      grep -qF "rpl_semi_sync_${role}_enabled?: "'string & =~"^(?i)(0|1|on|off)$"' "$(cue_path)" || return 1
    done
    grep -qF 'rpl_semi_sync_master_timeout?: int & >=0 & <=18446744073709551615 @storeResource()' "$(cue_path)"
  }

  It "constrains dynamic semisync switches and the unsigned timeout"
    When call check_semisync
    The status should be success
  End

  It "matches the metadata and current configuration inputs"
    When run python3 "$(chart_path)/hack/generate_config_constraint.py" --check
    The status should be success
  End

  It "passes generator and flagset/set regex unit tests"
    When run python3 -m unittest discover -s "$(chart_path)/hack" -p "test_*.py"
    The status should be success
    The stderr should include "OK"
  End

  awk_in_dyn_params() {
    awk -v hit_re="$1" '
      /^dynamicParameters:[[:space:]]*$/ { in_dyn=1; next }
      in_dyn && /^[A-Za-z]/ { in_dyn=0 }
      in_dyn && $0 ~ hit_re { print "ok"; exit }
    ' "$2"
  }
  Describe "dynamicParameters classification"
    It "lists rpl_semi_sync_master_enabled in dynamicParameters"
      When call awk_in_dyn_params \
        '^[[:space:]]+-[[:space:]]+rpl_semi_sync_master_enabled[[:space:]]*$' \
        "$(effect_scope_path)"
      The output should equal "ok"
    End

    It "lists rpl_semi_sync_slave_enabled in dynamicParameters"
      When call awk_in_dyn_params \
        '^[[:space:]]+-[[:space:]]+rpl_semi_sync_slave_enabled[[:space:]]*$' \
        "$(effect_scope_path)"
      The output should equal "ok"
    End

    It "does NOT list rpl_semi_sync_master_wait_for_slave_count in dynamicParameters (commit 16 MariaDB-unsupported drop)"
      # alpha.89 v1 commit 16 — MariaDB 11.4 does NOT support
      # this MySQL-specific variable. If it's in dynamicParameters
      # the reconfigureAction.persisted helper would attempt
      # `SET GLOBAL rpl_semi_sync_master_wait_for_slave_count`
      # which fails on MariaDB with `Unknown system variable`.
      When call awk_in_dyn_params \
        '^[[:space:]]+-[[:space:]]+rpl_semi_sync_master_wait_for_slave_count[[:space:]]*$' \
        "$(effect_scope_path)"
      The output should not equal "ok"
    End

    It "lists rpl_semi_sync_master_timeout in dynamicParameters"
      When call awk_in_dyn_params \
        '^[[:space:]]+-[[:space:]]+rpl_semi_sync_master_timeout[[:space:]]*$' \
        "$(effect_scope_path)"
      The output should equal "ok"
    End
  End

End
