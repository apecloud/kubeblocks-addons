# shellcheck shell=sh

Describe 'ApeCloud MySQL reconfigure contract'
  verify_chart() (
    set -eu
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    chart="$tmp/apecloud-mysql"
    cp -R .. "$chart"
    ln -s "$SHELLSPEC_CWD/addons/kblib" "$tmp/kblib"
    helm dependency build "$chart" >/dev/null
    helm template test "$chart" > "$tmp/resources.yaml"

    ruby -ryaml -ropen3 -rshellwords - "$tmp" <<'RUBY'
dir = ARGV.fetch(0)
resources = YAML.load_stream(File.read("#{dir}/resources.yaml")).compact
def find_one(items, label, &match)
  found = items.select(&match)
  abort "expected one #{label}, got #{found.size}" unless found.size == 1
  found.first
end

cmpd = find_one(resources, "mysql ComponentDefinition") do |resource|
  resource["kind"] == "ComponentDefinition" && resource.dig("metadata", "name").start_with?("apecloud-mysql-")
end.fetch("spec")
config = find_one(cmpd.fetch("configs"), "mysql config") { |c| c["name"] == "mysql-consensusset-config" }
action = config.fetch("reconfigure").fetch("exec")
abort "wrong reconfigure target" unless action["container"] == "mysql" && action["targetPodSelector"] == "All"
abort "unexpected reconfigure image" if action.key?("image")
command = action.fetch("command").dup
path = "/scripts/update-parameter.sh"
expected = "set -eu\n\n" + path + ' "$@"'
abort "wrong reconfigure command" unless command.size == 4 && command[0, 2] == ["/bin/sh", "-c"] &&
  command[2].chomp == expected && command[3] == "--"

stub = "#{dir}/update-parameter.sh"
File.write(stub, <<~'SH')
  #!/bin/sh
  printf '%s\000' "$@" > "$ARGS_FILE"
  if [ "$STATUS" != 0 ]; then printf '%s\n' 'key: test failure' >&2; fi
  exit "$STATUS"
SH
File.chmod(0700, stub)
command[2] = command[2].sub(path) { Shellwords.escape(stub) }
args_file = "#{dir}/args"
[["key"], ["key", ""], ["key", "a  b"], ["key", "value", "extra"]].each do |args|
  [0, 112, 1].each do |code|
    env = { "STATUS" => code.to_s, "ARGS_FILE" => args_file }
    out, err, status = Open3.capture3(env, *command, *args)
    abort "wrapper changed exit status or output" unless status.exitstatus == code && out.empty? &&
      err == (code.zero? ? "" : "key: test failure\n")
    abort "wrapper changed arguments" unless File.binread(args_file) == args.join("\0") + "\0"
  end
end

cmpv = find_one(resources, "mysql ComponentVersion") do |resource|
  resource["kind"] == "ComponentVersion" && resource.dig("metadata", "name") == "apecloud-mysql"
end
actions = cmpd.fetch("lifecycleActions")
releases = cmpv.fetch("spec").fetch("releases")
abort "missing mysql releases" if releases.empty?
releases.each do |release|
  images = release.fetch("images")
  mysql = images.fetch("mysql")
  abort "empty mysql image" if mysql.to_s.empty?
  %w[accountProvision dataDump dataLoad].each do |name|
    actions.fetch(name).fetch("exec")
    abort "inconsistent #{name} image" unless images.fetch(name) == mysql
  end
  actions.values.concat(cmpd.fetch("configs").map { |c| c["reconfigure"] }).compact.each do |a|
    next unless a.is_a?(Hash) && a["exec"]
    image = a["exec"]["image"]
    abort "conflicting exec image" unless image.to_s.empty? || image == mysql
  end
end

pd = find_one(resources, "mysql ParametersDefinition") do |resource|
  resource["kind"] == "ParametersDefinition" && resource.dig("metadata", "name") == "apecloud-mysql8.0-pd"
end.fetch("spec")
static = pd.fetch("staticParameters")
dynamic = pd.fetch("dynamicParameters")
%w[innodb_doublewrite_batch_size lc_messages_dir replicate-do-db replicate-do-table
   replicate-ignore-db replicate-ignore-table replicate-wild-do-table replicate-wild-ignore-table].each do |key|
  abort "wrong static classification for #{key}" unless static.count(key) == 1 && !dynamic.include?(key)
end
redo_key = "innodb_redo_log_capacity"
abort "wrong redo log classification" unless dynamic.count(redo_key) == 1 && !static.include?(redo_key)
RUBY
  )

  It 'forwards arguments and results, uses one execution image and classifies online changes'
    When call verify_chart
    The status should be success
  End
End
