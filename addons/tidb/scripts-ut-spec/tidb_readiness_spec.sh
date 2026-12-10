# shellcheck shell=sh

Describe "TiDB readiness"
  chart_path() {
    printf '%s' "${TIDB_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/tidb}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  check_readiness_contract() {
    rendered=$(helm template tidb "$(chart_path)" --show-only templates/cmpd-tidb.yaml) || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      definition = YAML.safe_load(STDIN.read, aliases: true)
      spec = definition.fetch("spec")
      raise "minReadySeconds changed" unless spec.fetch("minReadySeconds") == 30
      container = spec.fetch("runtime").fetch("containers").find { |c| c.fetch("name") == "tidb" }
      raise "missing tidb container" unless container
      probe = container["readinessProbe"]
      raise "missing readinessProbe" unless probe
      raise "readinessProbe must use tcpSocket port 4000" unless probe.fetch("tcpSocket") == {"port" => 4000}
      expected = {"initialDelaySeconds" => 5, "periodSeconds" => 5, "timeoutSeconds" => 3, "failureThreshold" => 3}
      expected.each do |field, value|
        raise "#{field} changed" unless probe.fetch(field) == value
      end
      raise "readinessProbe must not use plaintext httpGet" if probe.key?("httpGet")
      raise "livenessProbe must not be set" if container.key?("livenessProbe")
      raise "startupProbe must not be set" if container.key?("startupProbe")
      puts "tidb readiness is TLS-safe tcpSocket :4000 [5, 5, 3, 3]"
    '
  }

  It "checks the TiDB client port before marking the container ready"
    When call check_readiness_contract
    The status should be success
    The output should equal "tidb readiness is TLS-safe tcpSocket :4000 [5, 5, 3, 3]"
  End
End
