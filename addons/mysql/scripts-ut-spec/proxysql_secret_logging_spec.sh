# shellcheck shell=bash
# shellcheck disable=SC2016

Describe "ProxySQL root password disclosure contract"
  script_path="../scripts/configure-proxysql.sh"

  run_configuration() (
    unset __SOURCED__
    MYSQL_ROOT_USER="${1:-root}"
    MYSQL_ROOT_PASSWORD="${2:-fixture}"
    PROXYSQL_ADMIN_PASSWORD="${3:-fixture}"
    BACKEND_SERVER=mysql-0
    MYSQL_FQDNS=mysql-0
    MYSQL_PORT=3306
    mysql() {
      local query="${!#}"
      case "$query" in
        'select @@global.super_read_only;') echo 0 ;;
        *runtime_proxysql_servers*) echo 'server diagnostics' ;;
        *) echo 1 ;; # Keep the client ready even if the caller splits an argument.
      esac
      if [[ "$query" =~ [Ss][Hh][Oo][Ww][[:space:]]+[Vv][Aa][Rr][Ii][Aa][Bb][Ll][Ee][Ss] ]]; then
        echo 'variable dump'
      fi
    }
    source "$script_path"
  )

  check_wait_logs() {
    local user=root root_pass=sentinel-root-a admin_pass=sentinel-admin-a
    case "$1" in
      root_user) user='root user' ;;
      root_password) root_pass+=' sentinel-root-b' ;;
      admin_password) admin_pass+=' sentinel-admin-b' ;;
    esac
    local output waits
    output=$(run_configuration "$user" "$root_pass" "$admin_pass" 2>&1) || return 1
    # Report only success/failure, even when a regression exposes a fixture.
    [[ "$output" != *sentinel-root-* && "$output" != *sentinel-admin-* ]] || return 1
    waits=$(sed -n 's/^.*\] \(Waiting for host .*\)$/\1/p' <<< "$output")
    [[ "$waits" == $'Waiting for host mysql-0 to be online ...\nWaiting for host 127.0.0.1 to be online ...' ]]
  }

  It "logs only the expected wait hosts with a spaced root username"
    When call check_wait_logs root_user
    The status should be success
  End

  It "logs only the expected wait hosts with a spaced root password"
    When call check_wait_logs root_password
    The status should be success
  End

  It "logs only the expected wait hosts with a spaced admin password"
    When call check_wait_logs admin_password
    The status should be success
  End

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
