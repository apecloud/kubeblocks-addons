# shellcheck shell=sh

Describe "MySQL quorum roles"
  build_chart_dependencies() {
    helm dependency build --skip-refresh .. >/dev/null
  }
  BeforeAll build_chart_dependencies

  render_quorum_roles() {
    helm template mysql .. --show-only "templates/cmpd-$1.yaml" | ruby -ryaml -e '
      spec = YAML.safe_load(STDIN.read, aliases: true).fetch("spec")
      spec.fetch("roles").sort_by { |role| role.fetch("name") }.each do |role|
        puts "#{role.fetch("name")}=#{role.fetch("participatesInQuorum").inspect}"
      end
    '
  }

  Parameters
    mysql80-mgr
    mysql84-mgr
    mysql57
    mysql80
    mysql84
    mysql57-orc
    mysql80-orc
  End
  It "includes both data roles in the rolling update quorum for $1"
    When call render_quorum_roles "$1"
    The status should be success
    The line 1 should eq "primary=true"
    The line 2 should eq "secondary=true"
  End
End
