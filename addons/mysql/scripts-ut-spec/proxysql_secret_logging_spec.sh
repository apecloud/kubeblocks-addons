# shellcheck shell=bash
# shellcheck disable=SC2016

Describe "ProxySQL root password disclosure contract"
  script_path="../scripts/configure-proxysql.sh"

  run_configuration() (
    unset __SOURCED__
    MYSQL_ROOT_USER=root
    MYSQL_ROOT_PASSWORD=fixture
    PROXYSQL_ADMIN_PASSWORD=fixture
    BACKEND_SERVER=mysql-0
    MYSQL_FQDNS=mysql-0
    MYSQL_PORT=3306
    mysql() {
      local query="${!#}"
      case "$query" in
        'select 1;') echo 1 ;;
        'select @@global.super_read_only;') echo 0 ;;
        *runtime_proxysql_servers*) echo 'server diagnostics' ;;
      esac
      if [[ "$query" =~ [Ss][Hh][Oo][Ww][[:space:]]+[Vv][Aa][Rr][Ii][Aa][Bb][Ll][Ee][Ss] ]]; then
        echo 'variable dump'
      fi
    }
    source "$script_path"
  )

  It "prints server diagnostics without dumping ProxySQL variables"
    When call run_configuration
    The status should be success
    The stdout should include 'server diagnostics'
    The stdout should not include 'variable dump'
  End

  It "never interpolates MYSQL_ROOT_PASSWORD into a log call"
    When call sh -c '! grep -E '\''^[[:space:]]*log .*\$MYSQL_ROOT_PASSWORD'\'' "$1"' sh "$script_path"
    The status should be success
  End

  It "does not enable verbose mysql output for the password-bearing mysql_users statement"
    When call sh -c '! grep -E '\''mysql .*-[^ ]*vvv[^ ]* .*mysql_users'\'' "$1"' sh "$script_path"
    The status should be success
  End
End
