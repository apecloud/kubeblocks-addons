# shellcheck shell=sh

Describe "TiKV readiness"
  chart_path() {
    printf '%s' "${TIDB_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/tidb}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  render_probe() {
    rendered=$(helm template tidb "$(chart_path)" --show-only templates/cmpd-tikv.yaml) || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      containers = YAML.safe_load(STDIN.read).fetch("spec").fetch("runtime").fetch("containers")
      probe = containers.find { |c| c.fetch("name") == "tikv" }.fetch("readinessProbe")
      puts [probe.fetch("tcpSocket").fetch("port"), probe.fetch("initialDelaySeconds"),
            probe.fetch("periodSeconds"), probe.fetch("timeoutSeconds"), probe.fetch("failureThreshold")].inspect
    '
  }

  It "checks the TiKV peer port before marking the container ready"
    When call render_probe
    The status should be success
    The output should equal "[20160, 5, 5, 3, 3]"
  End
End
