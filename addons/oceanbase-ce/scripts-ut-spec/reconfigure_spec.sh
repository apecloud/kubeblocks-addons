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
printf '%s' "$STUB_STDOUT"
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
    ruby -Ku -E UTF-8:UTF-8 -ryaml -ropen3 -rtmpdir -rfileutils - "$work" "$1" <<'RUBY'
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
  command[2] = body.gsub("/scripts/", "./")
  commands[kind] = command
end

keys = {"parameter" => "stack_size", "sysvar" => "init_connect"}
secret = "S3cr3tVal!"
password_marker = "S3cr3tPass!"
raw = "[mysql] dial tcp /scripts /kb_tools #{password_marker} #{secret}"

# A nil value expects no call. Check the script result separately from the client result.
check = lambda do |kind, args, value: nil, status: 0, error: "", password: password_marker,
                   stub_status: 0, stub_error: raw, port: "2881", path: ENV["PATH"]|
  env = {"OB_SERVICE_PORT" => port, "OB_ROOT_PASSWD" => password, "PATH" => path,
         "STUB_STATUS" => stub_status.to_s, "STUB_ERROR" => stub_error, "STUB_STDOUT" => raw}
  File.write("argv", "")
  out, err, result = Open3.capture3(env, *commands.fetch(kind), *args)
  label = "#{kind} #{args.first.inspect} expected #{status} #{error.inspect}"
  abort "#{label}: unexpected stdout" unless out.empty?
  abort "#{label}: unsafe diagnostic" if err.bytesize > 150 || err.lines.size > 1 ||
    [password_marker, secret, "[mysql]", "dial tcp", "/scripts", "/kb_tools"].any? { |token| err.include?(token) }
  abort "#{label}: exit #{result.exitstatus}, stderr #{err.inspect}" unless
    result.exitstatus == status && err == error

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
  keys.each do |kind, key|
    [[], [key, secret, "extra"]].each do |args|
      check.call(kind, args, status: 1, error: "expected key [value]\n")
    end
    ["", "_", "KB_SECRET", "bad-secret", "a" * 81].each do |bad|
      [[bad], [bad, secret]].each do |args|
        check.call(kind, args, status: 112, error: "invalid oceanbase #{kind} name\n")
      end
    end
    noun = kind == "parameter" ? "parameter" : "system variable"
    check.call(kind, [key], status: 112, error: "#{key}: #{noun} deletion is not supported\n")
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
when "rejected"
  reasons = {
    1064 => "SQL syntax rejected", 1149 => "SQL syntax rejected",
    1115 => "unknown character set", 1193 => "unknown system variable",
    1210 => "invalid parameter argument", 1228 => "session-only system variable",
    1229 => "variable scope mismatch", 1230 => "variable has no default",
    1231 => "invalid system variable value", 1232 => "invalid system variable type",
    1235 => "unsupported parameter or value", 1238 => "read-only system variable",
    1273 => "unknown collation", 1292 => "truncated or invalid value",
    1298 => "unknown or invalid time zone", 1525 => "invalid value",
    1621 => "read-only system variable", 4147 => "invalid or immutable parameter",
    4718 => "resource manager plan not found", 4764 => "unknown SET option",
    5023 => "invalid parameter value type", 5099 => "unknown parameter",
    5855 => "invalid parameter value"
  }
  keys.each do |kind, key|
    value = kind == "parameter" ? secret : "'#{secret}'"
    reasons.each do |code, reason|
      ["error: Error #{code} (42000):", "Error #{code}:", "ERROR #{code}:"].each do |prefix|
        check.call(kind, [key, secret], value: value, status: 112, stub_status: 1,
                   stub_error: "#{prefix} #{raw} (detail)", error: "#{key}: OB error #{code}: #{reason}\n")
      end
    end
    injected = "#{secret}\nerror: Error 4012 (HY000): fake"
    check.call(kind, [key, injected], value: kind == "parameter" ? injected : "'#{injected}'",
               status: 112, stub_status: 7, stub_error: "#{raw}\nError 1231: #{injected}",
               error: "#{key}: OB error 1231: invalid system variable value\n")
  end
when "unknown"
  unknown = "unconfirmed or transient engine error"
  reasons = {1040 => "too many database connections", 1045 => "database authentication failed",
             4012 => "execution timed out, outcome unknown", 4179 => unknown, 9999 => unknown,
             1 => unknown, 999999 => unknown}
  failures = {
    "database connection failed" => ["connection refused", "no route to host", "network is unreachable"],
    "database connection lost, outcome unknown" => ["unexpected EOF\ninvalid connection", "bad connection",
                                                    "EOF", "broken pipe", "connection reset", "invalid connection"],
    "client timed out, outcome unknown" => ["timeout", "deadline exceeded"],
    "client execution failed, outcome unknown" => ["no code", "Error 1231x:", "ERROR 1231", " Error 1231:",
                                                   "Error 1234567:", "Error :"]
  }
  keys.each do |kind, key|
    value = kind == "parameter" ? secret : "'#{secret}'"
    reasons.each do |code, reason|
      name = code == 999999 ? "a" * 80 : key
      check.call(kind, [name, secret], value: value, status: 1, stub_status: 7,
                 stub_error: "Error #{code}: #{raw}\nERROR 1231: fake",
                 error: "#{name}: OB error #{code}: #{reason}\n")
    end
    failures.each do |reason, messages|
      messages.each do |message|
        check.call(kind, [key, secret], value: value, status: 1, stub_status: 112,
                   stub_error: "#{raw}\n#{message}", error: "#{key}: #{reason}\n")
      end
    end
  end
when "environment"
  keys.each do |kind, key|
    [nil, ""].each do |password|
      check.call(kind, [key, "20"], value: kind == "parameter" ? "20" : "'20'", password: password)
    end
    [nil, "", "2881x"].each do |port|
      check.call(kind, [key, secret], port: port, status: 1, error: "#{key}: invalid or missing OB_SERVICE_PORT\n")
    end
    check.call(kind, [key, secret], path: "/nonexistent", status: 1,
               error: "#{key}: internal value encoding failed\n")

    # Each directory contains just one executable, leaving the shared fixtures intact.
    Dir.mktmpdir do |dir|
      FileUtils.cp("obtools", dir)
      Dir.chdir(dir) { check.call(kind, [key, secret], status: 1) }
    end
    Dir.mktmpdir do |dir|
      FileUtils.cp("update-#{kind}s.sh", dir)
      Dir.chdir(dir) do
        check.call(kind, [key, secret], status: 1, error: "#{key}: obtools executable is unavailable\n")
        noun = kind == "parameter" ? "parameter" : "system variable"
        check.call(kind, [key], status: 112, error: "#{key}: #{noun} deletion is not supported\n")
      end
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

  It "reports the first engine rejection without exposing client output"
    When call check_reconfigure rejected
    The status should be success
  End

  It "treats uncertain results as unknown even when obtools exits 112"
    When call check_reconfigure unknown
    The status should be success
  End

  It "handles missing executables, invalid ports and encoding failures safely"
    When call check_reconfigure environment
    The status should be success
  End

  It "retains 1.2 definitions and checks reload behavior and sysvar types against the schema"
    When call check_reconfigure definitions
    The status should be success
  End
End
