# shellcheck shell=sh

Describe "MariaDB replication binlog durability"
  chart="${SHELLSPEC_CWD:?}/addons/mariadb"

  check_configmaps() {
    manifest="${SHELLSPEC_TMPBASE:?}/mariadb-binlog-$1.yaml"
    if [ "$1" = default ]; then
      set --
    else
      set -- --set "replication.mode=$1"
    fi
    helm template mariadb "$chart" --show-only templates/configmap.yaml "$@" > "$manifest" || return 1
    awk '
      /^---$/ { name = ""; next }
      /^  name: mariadb-.*-config-template$/ { name = $2; seen[name]++ }
      /^[[:space:]]*sync_binlog[[:space:]]*=/ {
        if ($0 !~ /^[[:space:]]*sync_binlog[[:space:]]*=[[:space:]]*1[[:space:]]*$/) bad++
        settings[name]++
      }
      END {
        split("replication semisync standalone galera", modes)
        for (i in modes) {
          name = "mariadb-" modes[i] "-config-template"
          expected = (modes[i] == "replication" || modes[i] == "semisync")
          if (seen[name] != 1 || settings[name] + 0 != expected) bad++
        }
        exit (bad > 0)
      }
    ' "$manifest"
  }

  check_parameters() {
    manifest="${SHELLSPEC_TMPBASE:?}/mariadb-binlog-params.yaml"
    helm template mariadb "$chart" --show-only templates/paramsdef.yaml > "$manifest" || return 1
    awk '
      /^---$/ { name = section = "" }
      /^  name: mariadb-.*-pd$/ { name = $2 }
      /^  [[:alpha:]]+Parameters:/ { section = $1 }
      $1 == "-" && $2 == "sync_binlog" { print name, section }
    ' "$manifest" | sort
  }

  It "renders sync_binlog only as a dynamic parameter in each ParametersDefinition"
    When call check_parameters
    The status should be success
    The output should equal "mariadb-galera-pd dynamicParameters:
mariadb-replication-pd dynamicParameters:
mariadb-standalone-pd dynamicParameters:"
  End

  Parameters
    "default"
    "async"
    "semisync"
  End
  It "renders sync_binlog = 1 only in replication and legacy semisync my.cnf with $1 mode"
    When call check_configmaps "$1"
    The status should be success
  End
End
