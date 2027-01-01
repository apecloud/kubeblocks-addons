# shellcheck shell=sh
# shellcheck disable=SC2016

Describe "PgBouncer main API integration"
  main_api_contract() {
    helm dependency build .. --skip-refresh >/dev/null || return
    RUBYOPT=-W0 ruby -ryaml -ropen3 -e '
      registry = ARGV.first
      command = ["helm", "template", "pool", ".."]
      command.concat(["--set", "image.registry=#{registry}"]) if registry
      output, error, status = Open3.capture3(*command)
      abort error unless status.success?
      docs = YAML.load_stream(output).compact
      abort "legacy renderer remains" if docs.any? { |d| d["kind"] == "ParamConfigRenderer" }
      definition = docs.find { |d| d["kind"] == "ComponentDefinition" }
      spec = definition.fetch("spec")
      account = spec.fetch("systemAccounts").fetch(0)
      abort "legacy account API" if account.key?("passwordGenerationPolicy")
      abort "missing password policy" unless account.dig("passwordConfig", "length") == 24
      config = spec.fetch("configs").fetch(0)
      pd = docs.find { |d| d["kind"] == "ParametersDefinition" }.fetch("spec")
      abort "wrong definition binding" unless pd["componentDef"] == definition.dig("metadata", "name")
      abort "wrong template binding" unless pd["templateName"] == config["name"]
      abort "wrong format" unless pd["fileName"] == "pgbouncer.ini" && pd.dig("fileFormatConfig", "iniConfig", "sectionName") == "pgbouncer"
      abort "legacy reload" if pd.key?("reloadAction")
      action = config.fetch("reconfigure").fetch("exec")
      abort "reload misses replicas" unless action["container"] == "pgbouncer" && action["targetPodSelector"] == "All"
      abort "wrong reload command" unless action["command"] == ["/kb-scripts/pgbouncer-reload.sh"]
      pod_ip = action.fetch("env", []).find { |env| env["name"] == "CURRENT_POD_IP" }
      abort "reload requires CURRENT_POD_IP from status.podIP" unless pod_ip&.dig("valueFrom", "fieldRef") == { "apiVersion" => "v1", "fieldPath" => "status.podIP" }
      version = docs.find { |d| d["kind"] == "ComponentVersion" }
      release = version.dig("spec", "releases").find { |r| r["serviceVersion"] == spec.fetch("serviceVersion") }
      expected = "#{registry || "docker.io"}/apecloud/pgbouncer:1.26.1"
      abort "expected reload image #{expected}, got #{action["image"].inspect}" unless action["image"] == expected
      abort "reload image differs from default release" unless release&.dig("images", "pgbouncer") == action["image"]
      pattern = spec.dig("serviceRefDeclarations", 0, "serviceRefDeclarationSpecs", 0, "serviceVersion")
      abort "invalid PostgreSQL version selector" unless Regexp.new(pattern).match?("17.11.0")
      puts "ok"
    ' "$@"
  }

  It "binds parameters, account generation and every replica reload using main APIs"
    When call main_api_contract
    The status should be success
    The output should eq "ok"
  End

  It "uses the default release image for reloads with a custom registry"
    When call main_api_contract registry.example.com
    The status should be success
    The output should eq "ok"
  End
End
