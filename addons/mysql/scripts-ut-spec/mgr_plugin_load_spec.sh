# shellcheck shell=sh

Describe "MySQL MGR plugin loading"
  check_mgr_plugins() {
    chart="${SHELLSPEC_CWD:?}/addons/mysql"
    config=$(helm template mysql "$chart" --show-only templates/config-templates.yaml) || return 1
    printf '%s\n' "$config" | grep -Fq 'mysql-8.0-mgr-config-template' || return 1
    if printf '%s\n' "$config" | grep -Eq '^[[:space:]]*plugin[-_]load[-_]add[[:space:]]*='; then
      return 1
    fi

    for version in 80 84; do
      definition=$(helm template mysql "$chart" --show-only "templates/cmpd-mysql${version}-mgr.yaml") || return 1
      for plugin in group_replication mysql_clone; do
        count=$(printf '%s\n' "$definition" | grep -Fc -- "--plugin-load-add=$plugin.so")
        [ "$count" = 1 ] || return 1
      done
    done
  }

  It "loads Group Replication and Clone once each outside the reconfigurable option file"
    When call check_mgr_plugins
    The status should be success
  End
End
