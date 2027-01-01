#!/usr/bin/env ruby
# Run from the repository root. Use the rendered commands and ConfigMap contents,
# redirecting only container paths and replacing external clients with stubs.
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'yaml'

CHARTS = %w[mysql apecloud-mysql postgresql vanilla-postgresql orioledb mariadb pulsar
            redis falkordb valkey nebula oceanbase-ce tidb rocketmq].freeze

CLIENT = <<~'SH'
  #!/bin/bash
  printf '%s\0' "$@" >> "$LOG"
  if [ -n "$FAIL" ]; then
    echo "$FAIL" >&2
    exit 1
  fi
  case "${0##*/}" in
    psql) cat >> "$LOG"; echo t ;;
    curl)
      if [ "$HTTP_PORT" = 19669 ]; then echo '{"errCode":0}'; else printf '\n200'; fi ;;
    redis-cli|valkey-cli)
      if [[ "$*" == *"CONFIG GET"* ]]; then
        printf '%s\n%s\n' "${!#}" "$EXPECTED"
      else
        echo "${REPLY:-OK}"
      fi ;;
    pd-ctl) echo "${REPLY:-Success!}" ;;
    mqadmin) echo "${REPLY:-update broker config success, 127.0.0.1:10911}" ;;
  esac
SH

def redirect(text, dir)
  text.gsub(%r{/(?:kb-)?scripts/}, "#{dir}/")
      .gsub('/var/lib/mysql/', "#{dir}/")
      .gsub('/kb_tools/', "#{dir}/").gsub('/kb_reload_tools/', "#{dir}/")
      .gsub('/pd-ctl', "#{dir}/pd-ctl")
      .gsub('/home/rocketmq/rocketmq-"${ROCKETMQ_VERSION}"/bin/', "#{dir}/")
      .gsub('cd /pulsar 2>/dev/null || cd /opt/pulsar', "cd #{dir}")
end

def check_chart(chart, dir)
  root = File.join(dir, "chart")
  FileUtils.cp_r("addons/#{chart}", root)
  FileUtils.mkdir_p("#{root}/charts")
  FileUtils.cp_r('addons/kblib', "#{root}/charts/kblib") if Dir.empty?("#{root}/charts")
  yaml, status = Open3.capture2('helm', 'template', 'test', root)
  abort "render failed: #{chart}" unless status.success?
  docs = YAML.load_stream(yaml).compact
  docs.select { |d| d['kind'] == 'ConfigMap' }.each do |cm|
    cm.fetch('data', {}).each do |name, body|
      next unless name.match?(/\A(?:.*\.sh|.*-parameter\.yaml)\z/) && File.basename(name) == name
      File.write("#{dir}/#{name}", redirect(body, dir), perm: 0o755)
    end
  end
  actions = docs.select { |d| d['kind'] == 'ComponentDefinition' }.flat_map do |d|
    d['spec'].fetch('configs', []).map { |c| c.dig('reconfigure', 'exec', 'command') }.compact
  end
  abort "no action: #{chart}" if actions.empty?
  actions.uniq.each do |action|
    command = action.map { |arg| redirect(arg, dir) }
    test_action(chart, command, dir)
  end
  puts "#{chart}: #{actions.size} rendered, #{actions.uniq.size} distinct commands passed"
end

def test_action(chart, command, dir)
  env = {
    'PATH' => "#{dir}:#{ENV.fetch('PATH')}", 'LOG' => "#{dir}/calls",
    'POSTGRES_PASSWORD' => 'test', 'POSTGRES_USER' => 'test', 'MARIADB_ROOT_PASSWORD' => 'test',
    'ALL_NAMESRV_FQDN' => 'test', 'NAMESRV_PORT' => '9876', 'BROKER_PORT' => '10911',
    'OB_SERVICE_PORT' => '2881', 'HTTP_PORT' => chart == 'nebula' ? '19669' : '',
    'MARIADB_REPLICATION_MODE' => '', '__SOURCED__' => nil
  }
  run = lambda do |args, success = true, overrides = {}|
    File.write(env['LOG'], '')
    out, err, status = Open3.capture3(env.merge(overrides), *command, *args)
    if status.success? != success || (out + err).include?('secret-value')
      abort "#{chart} #{args.inspect} exit #{status.exitstatus}: #{out} #{err}"
    end
    File.read(env['LOG']).delete_suffix("\0").split("\0", -1)
  end
  key = { 'mariadb' => 'sql_mode', 'nebula' => '--v', 'oceanbase-ce' => 'test_key' }.fetch(chart, 'test-key')
  [[], [''], [key, 'one', 'extra']].each do |args|
    raise chart unless run.call(args, false).empty?
  end
  case chart
  when 'mysql', 'apecloud-mysql'
    raise unless run.call(['max_connections', '251']).last == 'SET GLOBAL max_connections = 251;'
    error = { 'FAIL' => "ERROR 1193 (HY000) at line 1: Unknown system variable 'expire_logs_days'" }
    run.call(['expire_logs_days', '1'], false, error)
    raise unless run.call(['max_connections', '201']).last == 'SET GLOBAL max_connections = 201;'
    2.times { run.call(['expire_logs_days'], true, error) }
    2.times { raise unless run.call(['max_connections']).last == 'SET GLOBAL max_connections = DEFAULT;' }
    ['', 'null', 'DEFAULT', 'a b * $1'].each do |value|
      raise unless run.call(['init_connect', value]).last == "SET GLOBAL init_connect = '#{value}';"
    end
    run.call(['sql_mode', 'secret-value'], false, 'FAIL' => 'ERROR 1231 (42000): secret-value')
  when 'postgresql'
    ['', 'null', 'DEFAULT', 'a b * $1', nil, nil].each do |value|
      calls = run.call(['work_mem', value].compact)
      patch = JSON.parse(calls.fetch(calls.index('--data') + 1))
      raise unless patch == { 'postgresql' => { 'parameters' => { 'work_mem' => value } } }
      raise unless calls.last.end_with?('/reload')
    end
  when 'vanilla-postgresql', 'orioledb'
    ['', 'a b * $1'].each do |value|
      args = run.call(['log_line_prefix', value])
      raise unless args.include?("value=#{value}") && args.last.include?('ALTER SYSTEM SET')
    end
    2.times { raise unless run.call(['log_line_prefix']).last.include?('ALTER SYSTEM RESET') }
    run.call(['work_mem', 'invalid'], false, 'FAIL' => 'SQL error')
  when 'mariadb'
    file = "#{dir}/runtime-overrides.d/sql_mode.cnf"
    persisted = command.join.include?('OVERRIDES_DIR')
    raise unless run.call([key, '']).last == "SET GLOBAL \x60sql_mode\x60 = '';"
    raise if persisted && !File.file?(file)
    run.call([key], false, 'FAIL' => 'ERROR 1231')
    raise if persisted && !File.file?(file)
    2.times { raise unless run.call([key]).last == "SET GLOBAL \x60sql_mode\x60 = DEFAULT;" }
    raise if File.exist?(file)
    unknown = { 'FAIL' => "ERROR 1193 (HY000): Unknown system variable 'sql_mode'" }
    run.call([key], true, unknown)
    run.call([key, 'abc'], false, unknown)
    run.call([key, 'secret-value'], false, 'FAIL' => 'ERROR 1231 secret-value')
    raise unless run.call([key, "x\nother=1"], false).empty?
    if persisted
      mode = { 'MARIADB_REPLICATION_MODE' => 'semisync' }
      run.call(['rpl_semi_sync_master_enabled'], true, mode)
      raise unless File.read("#{dir}/runtime-overrides.d/rpl_semi_sync_master_enabled.cnf").include?('= ON')
    end
  when 'pulsar'
    raise unless run.call([key, '']) == ['brokers', 'update-dynamic-config', '--config', key, '--value', '']
    2.times { raise unless run.call([key]) == ['brokers', 'delete-dynamic-config', '--config', key] }
  else
    2.times { raise unless run.call([key], false).empty? }
    values = ['', '1']
    values << 'a b * $1'
    values.each do |value|
      args = run.call([key, value], true, 'EXPECTED' => value)
      case chart
      when 'nebula' then raise unless args.include?(JSON.generate('v' => value))
      when 'oceanbase-ce' then raise unless args.include?("#{key}=#{value}") || args.include?("#{key}='#{value}'")
      else raise unless args.each_cons(2).include?([key, value]) || args.last(3) == [key, '-v', value]
      end
    end
    run.call([key, '1'], false, 'FAIL' => 'rejected')
    run.call([key, ''], false, 'EXPECTED' => 'stale') if %w[redis valkey].include?(chart)
    if %w[redis falkordb valkey tidb rocketmq].include?(chart)
      run.call([key, '1'], false, 'REPLY' => 'ERR rejected')
    end
  end
end

CHARTS.each do |chart|
  Dir.mktmpdir do |dir|
    FileUtils.mkdir_p("#{dir}/bin")
    %w[mysql mariadb psql curl redis-cli valkey-cli obtools pd-ctl mqadmin bin/pulsar-admin].each do |cmd|
      File.write("#{dir}/#{cmd}", CLIENT, perm: 0o755)
    end
    File.write("#{dir}/timeout", "#!/bin/sh\nshift\nexec \"$@\"\n", perm: 0o755)
    check_chart(chart, dir)
  end
end
