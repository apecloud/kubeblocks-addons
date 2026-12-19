# shellcheck shell=sh

Describe "MySQL image pull policy"
  render_policies() {
    helm template mysql "${SHELLSPEC_CWD:?}/addons/mysql" "$@" | ruby -ryaml -e '
      policies = Hash.new(0)
      YAML.load_stream(STDIN.read).each do |document|
        next unless document && document["kind"] == "ComponentDefinition"
        runtime = document.fetch("spec").fetch("runtime")
        containers = runtime.fetch("initContainers", []) + runtime.fetch("containers")
        containers.each do |container|
          group = container.fetch("name") == "mysql-exporter" ? "exporter" : "other"
          policies[[group, container.fetch("imagePullPolicy")]] += 1
        end
      end
      policies.sort.each { |(group, policy), count| puts "#{group} #{policy} #{count}" }
    '
  }

  It "defaults every container to IfNotPresent"
    When call render_policies
    The status should be success
    The output should equal "exporter IfNotPresent 7
other IfNotPresent 28"
  End

  It "applies the global policy to every container"
    When call render_policies --set image.pullPolicy=Always
    The status should be success
    The output should equal "exporter Always 7
other Always 28"
  End

  It "allows exporters to override the global policy"
    When call render_policies --set image.pullPolicy=Always --set metrics.image.pullPolicy=IfNotPresent
    The status should be success
    The output should equal "exporter IfNotPresent 7
other Always 28"
  End
End
