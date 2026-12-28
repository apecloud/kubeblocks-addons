# shellcheck shell=sh

Describe "MariaDB replication binlog durability"
  chart="${SHELLSPEC_CWD:?}/addons/mariadb"

  check_configmaps() {
    manifest="${SHELLSPEC_TMPBASE:?}/mariadb-binlog.yaml"
    helm template mariadb "$chart" --show-only templates/configmap.yaml > "$manifest" || return 1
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

  It "renders sync_binlog = 1 only in replication and legacy semisync my.cnf"
    When call check_configmaps
    The status should be success
  End
End
