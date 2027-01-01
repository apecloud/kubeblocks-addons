# shellcheck shell=bash

Describe "MySQL online parameter updates"
  setup_mysql() {
    fixture=$(mktemp -d)
    export fixture PATH="$fixture:$PATH" mysql_error=""
    cat > "$fixture/mysql" <<'SH'
#!/bin/bash
printf '%s\n' "${!#}" >> "$fixture/query"
if [[ ${!#} == "SHOW GLOBAL VARIABLES "* ]]; then
  printf '%s' "${sizing_mode:-}"
  exit 0
fi
if [[ -n $mysql_error ]]; then
  printf '%s\n' "$mysql_error" >&2
  exit 1
fi
SH
    chmod +x "$fixture/mysql"
  }
  BeforeEach 'setup_mysql'
  AfterEach 'rm -rf "$fixture"'

  Describe "SQL literals and parameter names"
    Parameters
      max-connections 500 'max_connections = 500'
      long_query_time 0.5 'long_query_time = 0.5'
      optimizer_trace_offset -1 'optimizer_trace_offset = -1'
      x .5 'x = .5'
      x -0.25 'x = -0.25'
      sql_mode "" "sql_mode = ''"
      innodb_buffer_pool_size 128M 'innodb_buffer_pool_size = 134217728'
      innodb_buffer_pool_size 08M 'innodb_buffer_pool_size = 8388608'
      x 08K 'x = 8192'
      x 08KB 'x = 8192'
      x 08k 'x = 8192'
      x 08kb 'x = 8192'
      x 08MB 'x = 8388608'
      x 08m 'x = 8388608'
      x 08mb 'x = 8388608'
      x 08G 'x = 8589934592'
      x 08GB 'x = 8589934592'
      x 08g 'x = 8589934592'
      x 08gb 'x = 8589934592'
      init_connect "O'Reilly" "init_connect = 'O''Reilly'"
      general_log_file 'C:\a\b' "general_log_file = 'C:\\\\a\\\\b'"
      init_connect "x'; DROP DATABASE d; -- " "init_connect = 'x''; DROP DATABASE d; -- '"
      loose-loose-plugin ON "loose_plugin = 'ON'"
    End
    It "encodes $1 with value '$2' in a single SET GLOBAL statement"
      When run bash ../scripts/update-parameter.sh "$1" "$2"
      The status should equal 0
      The stdout should include "Set parameter"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "SET GLOBAL $3;"
    End
  End

  It "uses the server default for a single key"
    When run bash ../scripts/update-parameter.sh sql_mode
    The status should equal 0
    The stdout should include "Set parameter"
    The contents of file "$fixture/query" should equal "SET GLOBAL sql_mode = DEFAULT;"
  End

  It "does not substitute a compiled default for startup sizing"
    export sizing_mode=$'innodb_dedicated_server\tON'
    When run bash ../scripts/update-parameter.sh innodb_buffer_pool_size
    The status should be failure
    The stderr should include "automatic InnoDB sizing"
    The contents of file "$fixture/query" should not include "SET GLOBAL"
  End

  It "accepts absence only for the requested key"
    mysql_error="ERROR 1193 (HY000) at line 1: Unknown system variable 'other'"
    When run bash ../scripts/update-parameter.sh expire_logs_days
    The status should equal 1
    The stderr should include "ERROR 1193"
  End

  Describe "invalid parameter names"
    Parameters
      max.connections
      loose_
      loose-
      'a;b'
      1name
    End
    It "rejects the invalid name '$1' before invoking mysql"
      When run bash ../scripts/update-parameter.sh "$1" ON
      The status should equal 1
      The stdout should be blank
      The stderr should include "Invalid parameter name: $1"
      The file "$fixture/query" should not be exist
    End
  End

  Describe "authentication failures"
    Parameters
      x ""
      loose_x $'mysql: [Warning] Using a password on the command line interface can be insecure.\n'
    End
    It "reports authentication failures for $1 on stderr"
      mysql_error="${2}ERROR 1045 (28000): Access denied"
      When run bash ../scripts/update-parameter.sh "$1" 1
      The status should equal 1
      The stdout should be blank
      The stderr should include "ERROR 1045"
    End
  End

  Describe "optional parameters"
    Parameters
      loose_x
      loose-x
    End
    It "skips unknown optional parameter $1"
      mysql_error="ERROR 1193 (HY000): Unknown system variable 'x'"
      When run bash ../scripts/update-parameter.sh "$1" 1
      The status should equal 0
      The stdout should include "skipped"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "SET GLOBAL x = 1;"
    End
  End

  Describe "other mysql failures"
    Parameters
      x "ERROR 1193 (HY000): Unknown system variable 'x'"
      x "ERROR 1238 (HY000): Variable 'x' is a read only variable"
      x "ERROR 1228 (HY000): Variable 'x' is a SESSION variable"
      x "ERROR 1231 (42000): Variable 'x' can't be set to the value of '1'"
      x "ERROR 1232 (42000): Incorrect argument type to variable 'x'"
      x "ERROR 2003 (HY000): Can't connect to MySQL server"
      loose_x "ERROR 1238 (HY000): Variable 'x' is a read only variable"
      x "mysql: connection failed"
    End
    It "fails without echoing the submitted value for $1 on $2"
      mysql_error="$2"
      When run bash ../scripts/update-parameter.sh "$1" 1
      The status should equal 1
      The stdout should be blank
      The stderr should include "Failed to set parameter x"
      The stderr should not include "$mysql_error"
    End
  End
End
