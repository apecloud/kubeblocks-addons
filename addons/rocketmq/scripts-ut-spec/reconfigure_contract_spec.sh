# shellcheck shell=sh

Describe "Broker reconfigure Helm contract"
  check_rendered_chart() (
    tmp=$(mktemp -d) || return
    trap 'rm -rf "$tmp"' EXIT
    cp -R "${SHELLSPEC_CWD:?}/addons/rocketmq" "$SHELLSPEC_CWD/addons/kblib" "$tmp/" || return
    helm dependency build "$tmp/rocketmq" >/dev/null || return
    expected_image=$1
    shift
    helm template rocketmq "$tmp/rocketmq" "$@" \
      --show-only templates/cmpd-broker.yaml --show-only templates/cmpv-broker.yaml \
      --show-only templates/scripts.yaml --show-only templates/paramdef-broker.yaml \
      > "$tmp/rendered.yaml" || return

    cat > "$tmp/stub" <<'STUB'
#!/bin/sh
printf '%s\n' "$#"
for arg do printf '%s\n' "$arg"; done
if [ "$code" != 0 ]; then printf 'key: test failure\n' >&2; fi
exit "$code"
STUB
    chmod +x "$tmp/stub" || return

    ruby -ryaml -ropen3 -e '
      tmp, image = ARGV
      docs = YAML.load_stream(File.read("#{tmp}/rendered.yaml")).compact
      def named(items, name)
        items.find { |item| item["name"] == name } or abort "missing #{name}"
      end
      def resource(docs, kind, name)
        docs.find { |d| d["kind"] == kind && d.dig("metadata", "name") == name } or abort "missing #{name}"
      end

      broker = docs.find { |d| d["kind"] == "ComponentDefinition" }.fetch("spec")
      configs = broker.fetch("configs").select { |c| c.dig("reconfigure", "exec") }
      abort "unexpected reconfigure targets" unless configs.map { |c| c["name"] } == ["rocketmq-broker-config"]
      action = configs.first.fetch("reconfigure")
      command = action.fetch("exec")
      abort "unexpected selector" if action.key?("targetPodSelector") || command.key?("targetPodSelector")
      abort "wrong container" unless command["container"] == "rocketmq-broker"
      abort "wrong reconfigure image" unless command["image"] == image
      abort "wrong roleProbe image" unless broker.dig("lifecycleActions", "roleProbe", "exec", "image") == image
      version = resource(docs, "ComponentVersion", "rocketmq-broker")
      version.fetch("spec").fetch("releases").each do |release|
        abort "conflicting roleProbe image" if release.fetch("images").key?("roleProbe")
      end

      file = "update-broker-parameter.sh"
      cm = resource(docs, "ConfigMap", "rocketmq-broker4-scripts")
      source = File.read("#{tmp}/rocketmq/reloader/#{file}").chomp
      abort "missing broker script" unless !source.empty? && cm.dig("data", file) == source
      scripts = named(broker.fetch("scripts"), "rocketmq-broker-scripts")
      abort "wrong scripts template" unless scripts["template"] == cm.dig("metadata", "name")
      abort "wrong mode" unless scripts["defaultMode"] == 0555
      container = named(broker.dig("runtime", "containers"), "rocketmq-broker")
      mount = named(container.fetch("volumeMounts"), scripts.fetch("volumeName"))
      abort "wrong mount" unless mount["mountPath"] == "/scripts"

      wrapper = command.fetch("command")
      path = "/scripts/#{file}"
      abort "unexpected wrapper" unless wrapper == ["/bin/sh", "-c", "set -eu\nexec #{path} \"$@\"\n", "--"]
      wrapper[2] = wrapper[2].sub(path, %q{"$STUB"})
      [[[], 112], [["key"], 112], [["key", ""], 0], [["key", "a  b"], 1]].each do |args, code|
        env = {"STUB" => "#{tmp}/stub", "code" => code.to_s}
        out, err, status = Open3.capture3(env, *wrapper, *args)
        abort "argument loss" unless out == [args.size, *args].join("\n") + "\n"
        abort "status loss" unless status.exitstatus == code
        abort "stderr changed" unless err == (code.zero? ? "" : "key: test failure\n")
      end

      pd = resource(docs, "ParametersDefinition", "rocketmq-broker4-pd")
      cue = pd.dig("spec", "parametersSchema", "cue")
      abort "wrong trace key" unless cue.include?("traceTopicEnable?: bool") && !cue.include?("traceTopicEnablez")
    ' "$tmp" "$expected_image"
  )

  It "mounts and forwards updates with the default image"
    When call check_rendered_chart docker.io/apecloud/rocketmq:4.9.6-r1
    The status should be success
  End

  It "keeps action images aligned with a custom registry, repository and tag"
    When call check_rendered_chart reg.example.io/custom/rmq:4.9.6-custom \
      --set image.registry=reg.example.io --set image.repository=custom/rmq --set image.tag=4.9.6-custom
    The status should be success
  End
End
