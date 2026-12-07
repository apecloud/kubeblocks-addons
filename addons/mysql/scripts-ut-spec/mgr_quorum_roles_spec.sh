# shellcheck shell=sh

Describe "MySQL quorum roles"
  render_roles() {
    helm template mysql "${SHELLSPEC_CWD:?}/addons/mysql" --show-only "templates/cmpd-$1.yaml" |
      ruby -ryaml -e '
        roles = YAML.safe_load(STDIN.read, aliases: true).fetch("spec").fetch("roles")
        roles.sort_by { |role| role.fetch("name") }.each do |role|
          puts [role.fetch("name"), role.fetch("updatePriority"),
                role.fetch("isExclusive", false), role.fetch("participatesInQuorum")].join(" ")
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

  It "renders primary and secondary with the expected quorum, priority and exclusivity for $1"
    When call render_roles "$1"
    The status should be success
    The output should equal "primary 2 true $2
secondary 1 false $2"
  End
End
