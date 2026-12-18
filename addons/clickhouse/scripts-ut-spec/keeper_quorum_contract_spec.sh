# shellcheck shell=sh

Describe "ClickHouse Keeper quorum roles"
  build_chart_dependencies() {
    helm dependency build --skip-refresh .. >/dev/null
  }
  BeforeAll build_chart_dependencies

  render_quorum_roles() {
    helm template clickhouse .. --show-only "templates/cmpd-$1.yaml" | ruby -ryaml -e '
      spec = YAML.safe_load(STDIN.read, aliases: true).fetch("spec")
      spec.fetch("roles").sort_by { |role| role.fetch("name") }.each do |role|
        puts "#{role.fetch("name")}=#{role.fetch("participatesInQuorum").inspect}"
      end
    '
  }

  Parameters
    keeper
    keeper-22
  End
  It "counts the leader and followers as voters and excludes observers in $1"
    When call render_quorum_roles "$1"
    The status should be success
    The line 1 should eq "follower=true"
    The line 2 should eq "leader=true"
    The line 3 should eq "observer=false"
  End
End
