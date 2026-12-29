# shellcheck shell=sh

Describe 'OrioleDB reconfigure action'
  check_chart() (
    set -eu
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    chart="$tmp/orioledb"
    cp -R "$SHELLSPEC_CWD/addons/orioledb" "$chart"
    mkdir -p "$chart/charts"
    if [ ! -d "$chart/charts/kblib" ]; then
      cp -R "$SHELLSPEC_CWD/addons/kblib" "$chart/charts/kblib"
    fi
    expected=$1
    shift
    helm template contract "$chart" "$@" >"$tmp/rendered.yaml"
    ruby -ryaml -ropen3 - "$tmp" "$expected" <<'RUBY'
tmp, expected = ARGV
yaml = File.read("#{tmp}/rendered.yaml")
abort 'obsolete script path' if yaml.include?('/scripts/update-parameter.sh')
docs = YAML.load_stream(yaml).compact
def resource(docs, kind, name)
  docs.find { |d| d['kind'] == kind && d.dig('metadata', 'name') == name } ||
    abort("missing #{kind} #{name}")
end

spec = resource(docs, 'ComponentDefinition', 'orioledb-1.2.0-alpha.1').fetch('spec')
release = resource(docs, 'ComponentVersion', 'orioledb').dig('spec', 'releases', 0)
abort 'version drift' unless spec['serviceVersion'] == '16.33.0' &&
  release.values_at('name', 'serviceVersion') == ['pg-16.4.0', '16.4.0']
config = spec.fetch('configs').first
abort 'wrong config' unless config['name'] == 'orioledb-configuration'
action = config.fetch('reconfigure').fetch('exec')
abort 'wrong target' unless action.values_at('container', 'targetPodSelector') == ['orioledb', 'All']
abort 'wrong image' unless action['image'] == expected && release.dig('images', 'orioledb') == expected
actions = spec.fetch('lifecycleActions').values + spec.fetch('configs').map { |c| c['reconfigure'] }
execs = actions.compact.map { |a| a['exec'] }.compact
{'image' => expected, 'container' => 'orioledb'}.each do |key, value|
  abort "conflicting #{key}" unless execs.map { |e| e[key] }.compact.reject(&:empty?).uniq == [value]
end
abort 'unexpected action image' unless release.fetch('images').keys.sort == %w[init-syncer orioledb]

scripts = spec.fetch('scripts').find { |s| s['name'] == 'orioledb-scripts' }
abort 'wrong script volume' unless scripts.values_at('template', 'volumeName', 'defaultMode') ==
  ['orioledb-scripts', 'scripts', 0555]
container = spec.dig('runtime', 'containers').find { |c| c['name'] == 'orioledb' }
abort 'missing mount' unless container['volumeMounts'].any? { |m|
  m['name'] == 'scripts' && m['mountPath'] == '/kb-scripts'
}
script = resource(docs, 'ConfigMap', 'orioledb-scripts').dig('data', 'update-parameter.sh')
abort 'wrong reloader' unless script == File.read("#{tmp}/orioledb/reloader/update-parameter.sh").rstrip

cmd = action.fetch('command')
abort 'wrong wrapper' unless cmd.length == 4 && cmd.values_at(0, 1, 3) == ['/bin/sh', '-c', '--'] &&
  cmd[2].include?('set -eu') && cmd[2].include?('/kb-scripts/update-parameter.sh "$@"')
cmd[2] = cmd[2].gsub('/kb-scripts/', '"$SANDBOX"/')
target = "#{tmp}/update-parameter.sh"
def check(tmp, cmd, args, rc, diag)
  out, err, status = Open3.capture3({'SANDBOX' => tmp}, *cmd, *args)
  abort 'wrapper result mismatch' unless [out, err, status.exitstatus] == ['', diag, rc]
end
2.times do |i|
  if i == 1
    File.write(target, "#!/bin/sh\nexit 99\n")
    File.chmod(0444, target)
  end
  [[], [''], ['bad=name'], ['é'], ['a' * 129], ['work_mem', 'value'], ['_ext.key-1']].each do |args|
    prefix = ['work_mem', '_ext.key-1'].include?(args.first) ? "#{args.first}: " : ''
    check(tmp, cmd, args, 1, "#{prefix}reconfigure script is unavailable\n")
  end
end
File.unlink(target)
File.write(target, <<~'SH')
  #!/bin/sh
  [ "$1" = key ] || exit 99
  case "$#:${2-}" in
    1:) exit 0 ;;
    2:) echo 'key: rejected' >&2; exit 112 ;;
    '2:a  b') echo 'key: unknown' >&2; exit 1 ;;
    *) exit 99 ;;
  esac
SH
File.chmod(0755, target)
check(tmp, cmd, ['key'], 0, '')
check(tmp, cmd, ['key', ''], 112, "key: rejected\n")
check(tmp, cmd, ['key', 'a  b'], 1, "key: unknown\n")
RUBY
  )

  It 'uses the release image and preserves wrapper arguments and outcomes'
    When run check_chart docker.io/apecloud/orioledb:pg-16.4.0
    The status should be success
  End

  It 'falls back to docker.io for an empty registry'
    When run check_chart docker.io/apecloud/orioledb:pg-16.4.0 --set image.registry=
    The status should be success
  End

  It 'tracks registry, repository and tag overrides'
    When run check_chart registry.example.invalid/custom/orioledb:pg-16.4.0-test \
      --set image.registry=registry.example.invalid --set image.repository=custom/orioledb --set image.tag=pg-16.4.0-test
    The status should be success
  End
End
