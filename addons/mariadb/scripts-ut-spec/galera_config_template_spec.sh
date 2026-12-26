# shellcheck shell=sh

Describe "MariaDB Galera flush log configuration"
  manifest="${SHELLSPEC_TMPBASE:?}/mariadb.yaml"

  render_mariadb() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" > "$manifest"
  }
  BeforeAll render_mariadb

  check_flush_log() {
    awk -v resource="$1" -v name="$2" '
      /^---$/ { kind = root = section = ""; selected = 0; next }
      /^[[:space:]]*#/ || !NF { next }
      /^kind:/ { kind = $2 }
      /^[^ ]/ { root = $1; section = "" }
      /^  [^ ]/ { section = $1 }
      kind == resource && root == "metadata:" && /^  name:/ && $2 == name {
        selected = 1
        matches++
      }
      !selected { next }
      resource == "ConfigMap" && root == "data:" && section == "my.cnf:" {
        if (/^  my\.cnf: \|-$/) files++
        if (/^    innodb_flush_log_at_trx_commit[[:space:]]*=/) {
          settings++
          if ($0 ~ /= *1 *$/) valid++
        }
      }
      resource == "ParametersDefinition" && root == "spec:" && section == "dynamicParameters:" &&
        /^    - innodb_flush_log_at_trx_commit$/ { dynamic++ }
      END {
        if (matches != 1) exit 1
        if (resource == "ConfigMap") exit !(files == 1 && settings == 1 && valid == 1)
        exit (dynamic != 1)
      }
    ' "$manifest"
  }

  It "allows dynamic changes to innodb_flush_log_at_trx_commit for Galera"
    When call check_flush_log ParametersDefinition mariadb-galera-pd
    The status should be success
  End

  Parameters
    galera
    standalone
    replication
    semisync
  End

  It "defaults innodb_flush_log_at_trx_commit to 1 for $1"
    When call check_flush_log ConfigMap "mariadb-$1-config-template"
    The status should be success
  End
End
