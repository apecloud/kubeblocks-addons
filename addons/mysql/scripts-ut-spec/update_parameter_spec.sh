# shellcheck shell=bash

Describe "MySQL online parameter updates"
  setup() {
    query_file=$(mktemp)
    mysql_error=''
  }
  cleanup() { rm -f "$query_file"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  mysql() {
    printf '%s\n' "${!#}" >> "$query_file"
    if [[ -n "$mysql_error" ]]; then
      printf '%s\n' "$mysql_error" >&2
      return 1
    fi
  }

  Context "successful updates"
    Parameters
      'max-connections' '500' 'SET GLOBAL max_connections = 500;'
      'innodb_buffer_pool_size' '128M' 'SET GLOBAL innodb_buffer_pool_size = 134217728;'
      'init_connect' "O'Reilly" "SET GLOBAL init_connect = 'O''Reilly';"
      'general_log_file' "/var/log/mysql/O'Reilly\reports.log" "SET GLOBAL general_log_file = '/var/log/mysql/O''Reilly\\\\reports.log';"
      'loose-loose-plugin' 'ON' "SET GLOBAL loose_plugin = 'ON';"
    End
    It "applies $1 online in one query"
      When run source ../scripts/update-parameter.sh "$1" "$2"
      The status should be success
      The stdout should include 'Set parameter'
      The contents of file "$query_file" should equal "$3"
    End
  End

  Context "invalid identifiers"
    Parameters
      'max.connections'
      'loose_'
      'loose-'
    End
    It "rejects the invalid identifier '$1' before calling mysql"
      When run source ../scripts/update-parameter.sh "$1" 1
      The status should be failure
      The stderr should include 'Invalid parameter name'
      The contents of file "$query_file" should be blank
    End
  End

  It "reports that a read-only variable requires a restart"
    mysql_error="ERROR 1238 (HY000) at line 1: Variable 'server_uuid' is a read only variable"
    When run source ../scripts/update-parameter.sh server_uuid test
    The status should be success
    The stdout should include 'read-only'
    The stdout should include 'restart'
  End

  Context "unavailable optional variables"
    Parameters
      'loose_audit_log_policy'
      'loose-audit-log-policy'
    End
    It "skips the missing optional variable $1"
      mysql_error="ERROR 1193 (HY000) at line 1: Unknown system variable 'audit_log_policy'"
      When run source ../scripts/update-parameter.sh "$1" ALL
      The status should be success
      The stdout should include 'skipped'
      The contents of file "$query_file" should equal "SET GLOBAL audit_log_policy = 'ALL';"
    End
  End

  Context "failed updates"
    Parameters
      'unknown_setting' 'ERROR 1193 (HY000): Unknown system variable'
      'max_connections' 'ERROR 1231 (42000): Incorrect value'
      'loose_plugin_setting' "ERROR 1231 (42000): Incorrect value 'ERROR 1238 (HY000)'"
      'loose_plugin_setting' "ERROR 1231 (42000): Incorrect value 'ERROR 1193 (HY000)'"
      'max_connections' 'ERROR 1045 (28000): Access denied'
      'max_connections' 'ERROR 2003 (HY000): Cannot connect to server'
    End
    It "fails on $2 for $1 and preserves the diagnostic"
      mysql_error=$2
      When run source ../scripts/update-parameter.sh "$1" test
      The status should be failure
      The stderr should include "$mysql_error"
    End
  End
End
