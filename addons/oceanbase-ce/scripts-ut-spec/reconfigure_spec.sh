# shellcheck shell=bash

Describe "OceanBase CE reconfiguration"
  prepare_reconfigure() {
    local chart="$SHELLSPEC_CWD/addons/oceanbase-ce" script
    work=$(mktemp -d) || return
    helm dependency build "$chart" >/dev/null || return
    helm template t "$chart" >"$work/rendered.yaml" || return
    for script in update-parameters.sh update-sysvars.sh; do
      sed -e 's|/kb_reload_tools/obtools|./reload-obtools|g' \
          -e 's|/kb_tools/obtools|./obtools|g' \
          "$chart/reloader/$script" >"$work/$script" || return
    done

    # NUL terminators distinguish argument boundaries from embedded newlines.
    cat >"$work/obtools" <<'STUB'
#!/bin/sh
printf '%s\0\n' obtools "$@" >>argv
printf '%s' "$STUB_ERROR" >&2
exit "$STUB_STATUS"
STUB
    chmod +x "$work"/*.sh "$work/obtools"
  }
  cleanup_reconfigure() {
    rm -rf "$work"
  }
  BeforeAll 'prepare_reconfigure'
  AfterAll 'cleanup_reconfigure'

  check_reconfigure() {
    ruby -Ku -E UTF-8:UTF-8 -ryaml -ropen3 - "$work" "$1" <<'RUBY'
Dir.chdir(ARGV.fetch(0))
docs = YAML.load_stream(File.read("rendered.yaml")).compact
component = docs.find { |doc| doc["kind"] == "ComponentDefinition" }
configs = component.fetch("spec").fetch("configs")
commands = {}
{"parameter" => "oceanbase-config", "sysvar" => "oceanbase-sysvars"}.each do |kind, name|
  config = configs.find { |entry| entry["name"] == name }
  command = config.dig("reconfigure", "exec", "command")
  body = command.fetch(2)
  unless command == ["/bin/sh", "-c", body, "--"] && body.include?("set -eu") &&
         body.include?(%Q{/scripts/update-#{kind}s.sh "$@"})
    abort "unexpected #{kind} command: #{command.inspect}"
  end
  command[2] = body.sub("/scripts/", "./")
  commands[kind] = command
end

# Compare the entire call log, including the password option and number of calls.
check = lambda do |kind, args, value: nil, status: 0, error: "", password: "test password"|
  env = {"OB_SERVICE_PORT" => "2881", "OB_ROOT_PASSWD" => password,
         "STUB_STATUS" => status.to_s, "STUB_ERROR" => value.nil? ? "" : error}
  File.write("argv", "")
  out, err, result = Open3.capture3(env, *commands.fetch(kind), *args)
  label = "#{kind} #{args.inspect}"
  abort "#{label}: password leaked" if !password.to_s.empty? && (out + err).include?(password)
  abort "#{label}: exit #{result.exitstatus}, stdout #{out.inspect}, stderr #{err.inspect}" unless
    result.exitstatus == status && out.empty? && error === err

  expected = []
  unless value.nil?
    action = kind == "parameter" ? "param-update" : "var-update"
    expected = ["obtools", "--host", "127.0.0.1", "-uroot", "-P", "2881", action, "--set", "#{args.first}=#{value}"]
    expected += ["--scope", "BOTH"] if kind == "parameter"
    expected += ["-p", password] unless password.to_s.empty?
  end
  actual = File.read("argv").split("\0\n")
  abort "#{label}: unexpected obtools calls #{actual.inspect}" unless actual == expected
end

case ARGV.fetch(1)
when "arity"
  commands.each_key do |kind|
    key = kind == "parameter" ? "stack_size" : "init_connect"
    [[], [key, "x", "y"]].each { |args| check.call(kind, args, status: 1, error: /\Ausage:/i) }
    ["", "_", "KB_NAME", "bad-name"].each do |bad|
      check.call(kind, [bad], status: 1, error: "invalid oceanbase #{kind} name: #{bad}\n")
    end
    check.call(kind, ["", "x"], status: 1, error: "invalid oceanbase #{kind} name: \n")
    check.call(kind, [key], status: 1, error: "#{key} 不支持删除\n")
    check.call(kind, [key, ""], value: kind == "parameter" ? "" : "''")
  end
when "literals"
  %w[20 -1 1.5 18446744073709551615].each do |value|
    check.call("sysvar", ["connect_timeout", value], value: value)
  end
  %w[0 1 TRUE false TrUe].each { |value| check.call("sysvar", ["autocommit", value], value: value) }
  %w[ON OFF].each { |value| check.call("sysvar", ["autocommit", value], value: "'#{value}'") }
  ["1, GLOBAL read_only=1", "1\n2", "1\n", "--1", "1.2.3", ".5", "5."].each do |value|
    check.call("sysvar", ["connect_timeout", value], value: "'#{value}'")
  end
when "escaping"
  raw = "x' , y='1\\ $(echo test)\nline\n\n"
  escaped = "x'' , y=''1\\\\ $(echo test)\nline\n\n"
  check.call("parameter", ["stack_size", "x' , y='1"], value: "x'' , y=''1")
  check.call("parameter", ["stack_size", raw], value: escaped)
  check.call("sysvar", ["init_connect", raw], value: "'#{escaped}'")
  check.call("sysvar", ["init_connect", "123"], value: "'123'")
when "errors"
  {"parameter" => "stack_size", "sysvar" => "connect_timeout"}.each do |kind, key|
    [nil, ""].each { |password| check.call(kind, [key, "20"], value: "20", password: password) }
    [1, 7].each do |status|
      check.call(kind, [key, "20"], value: "20", status: status, error: "rejected\n")
    end
  end
when "definitions"
  definitions = docs.select { |doc| doc["kind"] == "ParametersDefinition" }
                    .map { |doc| [doc.dig("metadata", "name"), doc.fetch("spec")] }.to_h
  params = definitions.fetch("oceanbase-ce-parameters-cc")
  sysvars = definitions.fetch("oceanbase-ce-sysvars-cc")
  abort "missing static reload" unless params["reloadStaticParamsBeforeRestart"] == true
  abort "unexpected static reload" if sysvars.key?("reloadStaticParamsBeforeRestart")
  [params, sysvars].each do |spec|
    pattern = Regexp.new(spec.fetch("componentDef"))
    %w[1.2.0-alpha.0 1.2.0-alpha.1 1.2.0-alpha.2].each do |version|
      abort "missing #{version}" unless pattern.match?("oceanbase-ce-#{version}")
    end
    %w[1.0.2 1.1.0-alpha.0 1.20.0 1x2x0].each do |version|
      abort "unexpected #{version}" if pattern.match?("oceanbase-ce-#{version}")
    end
  end

  removed = %w[
    _enable_parallel_ddl _enable_parallel_dml _enable_parallel_query
    _force_order_preserve_set _force_parallel_ddl_dop _force_parallel_dml_dop
    _force_parallel_query_dop _ob_ols_policy_session_labels
    _ob_proxy_session_temporary_table_used _ob_proxy_weakread_feedback
    _ob_px_slave_mapping_threshold _px_broadcast_fudge_factor _px_min_granules_per_slave
    _px_partition_scan_threshold _set_reverse_dblink_infos _show_ddl_in_compat_mode
    binlog_checksum binlog_format binlog_rows_query_log_events character_set_system datadir
    debug_sync error_count have_query_cache identity is_result_accurate last_insert_id
    license log_bin log_row_value_options lower_case_table_names ncharacter_set_connection
    nls_calendar nls_characterset nls_comp nls_currency nls_date_format nls_date_language
    nls_dual_currency nls_iso_currency nls_language nls_length_semantics
    nls_nchar_characterset nls_nchar_conv_excp nls_numeric_characters nls_sort nls_territory
    nls_timestamp_format nls_timestamp_tz_format ob_capability_flag ob_compatibility_mode
    ob_default_lob_inrow_threshold ob_enable_rich_error_msg ob_enable_show_trace
    ob_global_debug_sync ob_last_schema_version ob_org_cluster_id
    ob_proxy_global_variables_version ob_proxy_partition_hit ob_proxy_set_trx_executed
    ob_proxy_user_privilege ob_safe_weak_read_snapshot ob_statement_trace_id ob_trace_info
    plsql_ccflags plsql_warnings plugin_dir query_cache_type server_uuid system_time_zone
    timestamp tracefile_identifier version_comment warning_count
  ]
  scope = sysvars.fetch("dynamicParameters")
  fields = sysvars.dig("parametersSchema", "cue").scan(/^[ \t]+(\w+): (.*)$/).to_h
  remaining = removed & (scope + fields.keys)
  abort "unsupported variables: #{remaining}" unless remaining.empty?
  abort "unexpected sysvar counts: #{scope.size}, #{fields.size}" unless
    scope.size == 162 && scope.uniq.size == 162 && fields.size == 146
  abort "missing scope" unless (fields.keys - scope).empty?
  abort "missing schema" unless (scope - fields.keys).all? { |name| name.start_with?("_") }

  fields.each do |name, type|
    next unless type == "string" || type.start_with?("int")
    check.call("sysvar", [name, "123"], value: type == "string" ? "'123'" : "123")
  end
  # These string variables have no CUE fields.
  %w[
    _clear_last_archive_timestamp _create_audit_purge_job _drop_audit_purge_job
    _set_last_archive_timestamp _set_purge_job_interval _set_purge_job_status
  ].each { |name| check.call("sysvar", [name, "123"], value: "'123'") }
else
  abort "unknown scenario"
end
RUBY
  }

  It "distinguishes deletion, invalid arguments and empty values in both rendered commands"
    When call check_reconfigure arity
    The status should be success
  End

  It "accepts only whole decimal and boolean literals without quotes"
    When call check_reconfigure literals
    The status should be success
  End

  It "escapes one value and preserves embedded and trailing newlines"
    When call check_reconfigure escaping
    The status should be success
  End

  It "propagates obtools errors once and keeps credentials out of logs"
    When call check_reconfigure errors
    The status should be success
  End

  It "retains 1.2 definitions and checks reload behavior and sysvar types against the schema"
    When call check_reconfigure definitions
    The status should be success
  End
End
