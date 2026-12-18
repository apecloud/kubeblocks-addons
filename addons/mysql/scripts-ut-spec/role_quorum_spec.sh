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
    mysql80-mgr true
    mysql84-mgr true
    mysql57 false
    mysql80 false
    mysql84 false
    mysql57-orc false
    mysql80-orc false
  End
  It "sets quorum participation for both data roles in $1 to $2"
    When call render_quorum_roles "$1"
    The status should be success
    The line 1 should eq "primary=$2"
    The line 2 should eq "secondary=$2"
  End
End
