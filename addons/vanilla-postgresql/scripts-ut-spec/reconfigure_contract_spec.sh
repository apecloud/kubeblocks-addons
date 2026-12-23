# shellcheck shell=sh

Describe 'vanilla-postgresql reconfigure action'
  render_and_check() (
    tmp=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmp"' EXIT
    chart=$tmp/vanilla-postgresql
    cp -R .. "$chart" || exit 1
    rm -rf "$chart/charts" "$chart/Chart.lock"
    mkdir "$chart/charts" || exit 1
    cp -R ../../kblib "$chart/charts/kblib" || exit 1
    helm template reconfigure "$chart" "$@" > "$tmp/rendered.yaml" || exit 1
    ruby -ryaml -ropen3 - "$tmp" <<'RUBY'
tmp = ARGV.fetch(0)
docs = YAML.load_stream(File.read("#{tmp}/rendered.yaml")).compact
definitions = docs.select { |d| d['kind'] == 'ComponentDefinition' }
versions = docs.select { |d| d['kind'] == 'ComponentVersion' }
abort 'expected four definitions' unless definitions.size == 4
stub = "#{tmp}/update-parameter.sh"
File.write(stub, <<'SH')
#!/bin/sh
printf '%s\0' "$@"
if [ "$STATUS" != 0 ]; then printf 'key: rejected\n' >&2; fi
exit "$STATUS"
SH
File.chmod(0700, stub)

%w[vanilla-postgresql-12 vanilla-postgresql-14 vanilla-postgresql-15 supabase-15].each do |name|
  spec = definitions.find { |d| d.dig('metadata', 'name').start_with?(name + '-') }.fetch('spec')
  server = spec.dig('runtime', 'containers').find { |c| c['name'] == 'postgresql' }
  mount = server.fetch('volumeMounts').find { |m| m['name'] == 'scripts' }
  abort "#{name}: scripts mount" unless mount.fetch('mountPath') == '/kb-scripts'
  scripts = spec.fetch('scripts').find { |s| s['volumeName'] == 'scripts' }
  cm = docs.find { |d| d['kind'] == 'ConfigMap' && d.dig('metadata', 'name') == scripts.fetch('template') }
  script = File.read("#{tmp}/vanilla-postgresql/reloader/update-parameter.sh").rstrip
  abort "#{name}: script content" unless cm.dig('data', 'update-parameter.sh') == script

  supabase = name == 'supabase-15'
  config = supabase ? 'supabase-postgresql-configuration' : 'vanilla-postgresql-configuration'
  configs = spec.fetch('configs')
  action = configs.find { |c| c['name'] == config }.fetch('reconfigure').fetch('exec')
  version = versions.find { |v| v.dig('metadata', 'name') == (supabase ? 'supabase' : 'vanilla-postgresql') }
  release = version.dig('spec', 'releases').find { |r| r['serviceVersion'] == spec['serviceVersion'] }
  image = release.fetch('images').fetch('postgresql')
  abort "#{name}: execution image" unless action.fetch('image') == image
  abort "#{name}: target" unless action.values_at('container', 'targetPodSelector') == %w[postgresql All]
  actions = spec.fetch('lifecycleActions').values + configs.map { |c| c['reconfigure'] }.compact
  execs = actions.map { |a| a['exec'] }.compact
  {'image' => image, 'container' => 'postgresql'}.each do |field, expected|
    values = execs.map { |e| e[field] }.compact.reject(&:empty?).uniq
    abort "#{name}: conflicting #{field}" unless values == [expected]
  end

  command = action.fetch('command').dup
  abort "#{name}: shell wrapper" unless command.values_at(0, 1, 3) == %w[/bin/sh -c --]
  path = '/kb-scripts/update-parameter.sh'
  abort "#{name}: script invocation" unless command[2].lines.map(&:strip).reject(&:empty?) == ['set -eu', path + ' "$@"']
  command[2] = command[2].sub(path, '"$STUB"')
  [['key'], ['key', ''], ['key', 'a  b']].zip([0, 112, 1]).each do |args, rc|
    out, err, status = Open3.capture3({'STUB' => stub, 'STATUS' => rc.to_s}, *command, *args)
    abort "#{name}: wrapper arguments" unless out == args.join("\0") + "\0"
    abort "#{name}: wrapper result" unless status.exitstatus == rc && err == (rc.zero? ? '' : "key: rejected\n")
  end
end
RUBY
  )

  It 'matches each release and forwards arguments and results'
    When call render_and_check
    The status should be success
  End

  It 'follows the configured registry and repositories'
    When call render_and_check --set image.registry=registry.example.invalid --set image.repository=custom/pg --set image.supabase.repository=custom/supabase
    The status should be success
  End
End
