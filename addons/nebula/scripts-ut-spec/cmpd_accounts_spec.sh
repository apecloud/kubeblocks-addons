# shellcheck shell=bash
# shellcheck disable=SC2016

Describe "NebulaGraph v1 account generation and credential consumers"
  validate_accounts() {
    helm template kb-addon-nebula .. | ruby -ryaml -e '
      documents = YAML.load_stream($stdin.read).compact
      definitions = documents.select { |d| d["kind"] == "ComponentDefinition" }
      graphd = definitions.find { |d| d.dig("metadata", "name").start_with?("nebula-graphd-") }
      storaged = definitions.find { |d| d.dig("metadata", "name").start_with?("nebula-storaged-") }
      abort "missing graphd or storaged ComponentDefinition" unless graphd && storaged
      abort "graphd must use the v1 account API" unless graphd["apiVersion"] == "apps.kubeblocks.io/v1"
      root = graphd.fetch("spec").fetch("systemAccounts").find { |a| a["name"] == "root" }
      abort "missing initialized root account" unless root && root["initAccount"] == true
      abort "unsupported legacy password field" if root.key?("passwordGenerationPolicy")
      expected = {"length" => 16, "numDigits" => 8, "numSymbols" => 1, "symbolCharacters" => "@#%&!", "letterCase" => "MixedCases"}
      abort "missing or changed password constraints" unless root["passwordConfig"] == expected
      [graphd, storaged].each do |definition|
        name = definition.dig("metadata", "name")
        password = definition.fetch("spec").fetch("vars").find { |v| v["name"] == "NEBULA_ROOT_PASSWORD" }
        credential = password&.dig("valueFrom", "credentialVarRef")
        abort "#{name}: password must consume required root credential" unless credential && credential["name"] == "root" && credential["password"] == "Required"
        if definition == storaged
          abort "storaged must consume the graphd root account" unless credential["compDef"] == "nebula-graphd"
        end
      end
      post_provision = graphd.dig("spec", "lifecycleActions", "postProvision", "exec", "command").join(" ")
      abort "graphd must initialize the generated password" unless post_provision.include?("ALTER USER root WITH PASSWORD") && post_provision.include?("${NEBULA_ROOT_PASSWORD}")
      abort "graphd must use the shared console" unless post_provision.include?("/usr/local/nebula/console/nebula-console")
      puts "account generation and credential consumers passed"
    '
  }

  It "renders v1 passwordConfig and binds graphd and storaged to the generated root credential"
    When call validate_accounts
    The status should be success
    The output should include "account generation and credential consumers passed"
  End
End

Describe "NebulaGraph kbagent images"
  validate_kbagent_images() {
    helm template kb-addon-nebula .. | ruby -ryaml -e '
      documents = YAML.load_stream($stdin.read).compact
      definitions = documents.select { |d| d["kind"] == "ComponentDefinition" }
      images = []
      %w[graphd metad storaged].each do |component|
        definition = definitions.find { |d| d.dig("metadata", "name").start_with?("nebula-#{component}-") }
        spec = definition.fetch("spec")
        config = spec.fetch("configs").find { |c| c["name"] == "nebula-#{component}-config" }
        exec = config.fetch("reconfigure").fetch("exec")
        abort "#{component}: wrong reconfigure container" unless exec["container"] == component
        abort "#{component}: unexpected reconfigure image" if exec.key?("image")
        spec.fetch("lifecycleActions", {}).each do |action, settings|
          images << [component, action] if settings.fetch("exec", {}).key?("image")
        end
      end
      abort "only storaged memberLeave may specify an image" unless images == [["storaged", "memberLeave"]]
    '
  }

  It "targets each component for reconfiguration and allows only storaged memberLeave to override the image"
    When call validate_kbagent_images
    The status should be success
  End
End

Describe "NebulaGraph reconfigure arguments"
  validate_reconfigure_args() {
    helm template kb-addon-nebula .. | ruby -ryaml -ropen3 -rtmpdir -rshellwords -e '
      definitions = YAML.load_stream($stdin.read).compact.select { |d| d["kind"] == "ComponentDefinition" }
      Dir.mktmpdir do |dir|
        recorder = File.join(dir, "record")
        File.write(recorder, %q{#!/bin/sh
for arg do
  printf "%s\0" "$arg"
done
exit "$RECORDER_STATUS"
})
        File.chmod(0700, recorder)
        %w[graphd metad storaged].each do |component|
          definition = definitions.find { |d| d.dig("metadata", "name").start_with?("nebula-#{component}-") }
          config = definition.fetch("spec").fetch("configs").find { |c| c["name"] == "nebula-#{component}-config" }
          command = config.fetch("reconfigure").fetch("exec").fetch("command").map do |part|
            part.sub("/scripts/update-parameter.sh") { Shellwords.escape(recorder) }
          end
          [[], ["k"], ["k", ""], ["k", "a \"quoted value\""]].each do |args|
            [0, 112, 1].each do |expected|
              out, err, status = Open3.capture3({"RECORDER_STATUS" => expected.to_s}, *command, *args)
              abort "#{component}: expected #{expected}, got #{status.exitstatus}: #{err}" unless status.exitstatus == expected
              abort "#{component}: argv changed for #{args.inspect}" unless out == args.map { |arg| arg + "\0" }.join
            end
          end
        end
      end
    '
  }

  It "preserves argv and exit status on all three components"
    When call validate_reconfigure_args
    The status should be success
  End
End

Describe "NebulaGraph parameter scope"
  validate_minloglevel_scope() {
    helm template kb-addon-nebula .. | ruby -ryaml -e '
      definitions = YAML.load_stream($stdin.read).compact.select { |d| d["kind"] == "ParametersDefinition" }
      %w[graphd metad storaged].each do |component|
        definition = definitions.find { |d| d.dig("metadata", "name") == "nebula-#{component}-pd" }
        spec = definition.fetch("spec")
        expected = component == "storaged" ? "staticParameters" : "dynamicParameters"
        %w[staticParameters dynamicParameters immutableParameters].each do |scope|
          count = spec.fetch(scope).count("--minloglevel")
          abort "#{component}: unexpected --minloglevel count in #{scope}: #{count}" unless count == (scope == expected ? 1 : 0)
        end
      end
    '
  }

  It "makes --minloglevel static only for storaged and dynamic for graphd and metad"
    When call validate_minloglevel_scope
    The status should be success
  End
End
