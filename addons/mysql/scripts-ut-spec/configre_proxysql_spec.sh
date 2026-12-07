# shellcheck shell=bash
# shellcheck disable=SC2034

# shellcheck shell=bash

Describe "ProxySQL Configuration Script Tests"
  Include ../scripts/configure-proxysql.sh

  Describe "Log Function Tests"

    It "outputs a log message"
      When call log "INFO" "Test log message"
      The status should be success
      The stdout should include "Test log message"
    End

    It "outputs a correctly formatted log message"
      When call log "INFO" "Test log message"
      The status should be success
      The stdout should match pattern "*[0-9][0-9]/[0-9][0-9]/[0-9][0-9]*"
    End
  End

  Describe "MySQL Exec Function Tests"

    It "executes MySQL command successfully"
      mysql() {
        echo "MySQL command executed: $*"
        return 0
      }
      When call mysql_exec "root" "password" "localhost" "3306" "SELECT 1"
      The status should be success
      The stdout should match pattern "MySQL command executed: * SELECT 1"
    End

    It "fails to execute MySQL command"
      mysql() {
        echo "MySQL command failed: $*">&2
        return 1
      }
      When call mysql_exec "root" "password" "localhost" "3306" "INVALID COMMAND"
      The status should be failure
      The stderr should match pattern "MySQL command failed: * INVALID COMMAND"
    End
  End

  Describe "Credential arguments during ProxySQL configuration"
    run_configuration() (
      unset __SOURCED__
      local fixture_group_name="$1"
      MYSQL_ROOT_USER="a root'user"
      MYSQL_ROOT_PASSWORD=$'root\' $[*]\n'
      PROXYSQL_ADMIN_PASSWORD='admin $[*]'
      BACKEND_SERVER=mysql-0
      MYSQL_FQDNS=mysql-0
      MYSQL_PORT=3306
      BACKEND_TLS_ENABLED=true
      local expected_values=$'values (\'a root\'\'user\',\'root\'\' $[*]\n\',1)'

      # Keep the test fast if a broken argv prevents the readiness check.
      sleep() { exit 1; }
      mysql() {
        local query="${!#}"
        if [[ "$1" == -uadmin ]]; then
          if [[ $# != 6 || "$2" != "-p$PROXYSQL_ADMIN_PASSWORD" ||
                "$3" != -h127.0.0.1 || "$4" != -P6032 ]]; then
            echo 'invalid admin arguments' >&3
          fi
          case "$query" in
            *'insert or replace into mysql_users'*)
              [[ "$5" == -e && "$query" == *"$expected_values"* ]] && echo 'quiet credential write' >&3 ;;
            *'insert or replace into mysql_group_replication_hostgroups'*) echo 'group hostgroups' >&3 ;;
            *'insert or replace into mysql_replication_hostgroups'*) echo 'ordinary hostgroups' >&3 ;;
          esac
          return 0
        fi

        if [[ "$1" == -vvv && "$2" == -f ]]; then
          echo 'execution options' >&3
          shift 2
        fi
        if [[ "$1" == --user=admin ]]; then
          [[ $# == 6 && "$2" == "--password=$PROXYSQL_ADMIN_PASSWORD" &&
             "$3" == --host=127.0.0.1 && "$4" == -P6032 && "$5" == -NBe ]] || echo 'invalid admin arguments' >&3
        else
          [[ $# == 7 && "$1" == --ssl-ca=/var/lib/certs/ca.crt &&
             "$2" == "--user=$MYSQL_ROOT_USER" && "$3" == "--password=$MYSQL_ROOT_PASSWORD" &&
             "$4" == "--host=$BACKEND_SERVER" && "$5" == -P3306 && "$6" == -NBe ]] || echo 'invalid backend arguments' >&3
        fi
        case "$query" in
          'select 1;') echo 1 ;;
          'select @@global.super_read_only;') echo 0 ;;
          'select @@global.group_replication_group_name;') echo "$fixture_group_name" ;;
          'select @@version') echo '8.0' ;;
        esac
      }

      source ../scripts/configure-proxysql.sh 3>&1 >/dev/null
    )

    It "preserves credential arguments and SQL literals with ordinary replication"
      When call run_configuration NULL
      The status should be success
      The stdout should include 'quiet credential write'
      The stdout should include 'ordinary hostgroups'
      The stdout should include 'execution options'
      The stdout should not include 'invalid'
    End

    It "preserves credential arguments and SQL literals with group replication"
      When call run_configuration group
      The status should be success
      The stdout should include 'quiet credential write'
      The stdout should include 'group hostgroups'
      The stdout should include 'execution options'
      The stdout should not include 'invalid'
    End
  End

  Describe "Wait for MySQL Function Tests"
    setup() {
      # Mock the mysql_exec function to simulate MySQL responses
      mysql_exec() {
        if [ "$5" == "select 1;" ]; then
          echo "1"
          return 0
        else
          return 1
        fi
      }
    }
    Before 'setup'

    It "waits for MySQL to be online"
      When call wait_for_mysql "root" "password" "localhost" "3306"
      The output should include "Waiting for host localhost to be online ..."
      The status should be success
    End

    # no test for this case, as it will abort
    # It "fails to wait for MySQL to be online"
    #   mysql_exec() {
    #     echo failed
    #     return 1
    #   }
    #   sleep() {
    #   }

    #   When call wait_for_mysql "root" "password" "localhost" "3306"
    #   The output should include "Server localhost start failed ..."
    #   The status should be failure
    # End
  End
End
