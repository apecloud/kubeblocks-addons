# shellcheck shell=bash

Describe "MySQL online parameter updates"
  setup_mysql() {
    fixture=$(mktemp -d)
    export fixture PATH="$fixture:$PATH" mysql_error="" sizing="" sizing_error=""
    export MYSQL_ADMIN_USER=fixture_admin MYSQL_ADMIN_PASSWORD=fixture_password
    show_query="SHOW GLOBAL VARIABLES WHERE Variable_name = 'innodb_dedicated_server';"
    cat > "$fixture/mysql" <<'SH'
#!/bin/bash
printf '%s\n' "${!#}" >> "$fixture/query"
# A default reset would turn off the replica's write protection.
if [[ -f $fixture/replica ]]; then
  shopt -s nocasematch
  case "${!#}" in
    "SET GLOBAL read_only = DEFAULT;") echo '0 0' > "$fixture/replica" ;;
    "SET GLOBAL super_read_only = DEFAULT;") echo '1 0' > "$fixture/replica" ;;
  esac
fi
[[ $1 == "--user=$MYSQL_ADMIN_USER" && $2 == "--password=$MYSQL_ADMIN_PASSWORD" ]] || exit 1
printf '%s\n' 'mysql: [Warning] Using a password on the command line interface can be insecure.' >&2
if [[ ${!#} == SHOW* ]]; then
  if [[ -n $sizing_error ]]; then
    printf '%s\n' "$sizing_error" >&2
    exit 1
  fi
  printf '%s\n' "$sizing"
  exit 0
fi
# Neither client output nor a write to an inherited diagnostic fd may escape.
printf '%s\n' "$MYSQL_ADMIN_USER $MYSQL_ADMIN_PASSWORD ${!#}"
(printf '%s\n' "$MYSQL_ADMIN_PASSWORD" >&3) 2>/dev/null || :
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
      read_only 1 'read_only = 1'
      super-read-only ON "super_read_only = 'ON'"
      max-connections 500 'max_connections = 500'
      long_query_time 0.5 'long_query_time = 0.5'
      optimizer_trace_offset -1 'optimizer_trace_offset = -1'
      x .5 'x = .5'
      x -0.25 'x = -0.25'
      sql_mode "" "sql_mode = ''"
      sql_mode DEFAULT "sql_mode = 'DEFAULT'"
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
      The stdout should equal "Set parameter ${3%% *}"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "SET GLOBAL $3;"
    End
  End

  It "reports missing arguments without invoking mysql"
    When run bash ../scripts/update-parameter.sh
    The status should equal 1
    The stdout should be blank
    The stderr should equal "Invalid argument count"
    The file "$fixture/query" should not be exist
  End

  It "reports extra arguments without echoing them"
    When run bash ../scripts/update-parameter.sh x secret_value extra
    The status should equal 1
    The stdout should be blank
    The stderr should equal "Invalid argument count"
    The file "$fixture/query" should not be exist
  End

  Describe "invalid parameter names"
    Parameters
      empty ""
      dot max.connections
      empty_prefix loose_
      empty_dash_prefix loose-
      semicolon 'a;b'
      leading_digit 1name
      newline $'bad\nsecret_key'
      carriage_return $'secret_key\r'
      non_ascii café
      overlong a1234567890123456789012345678901234567890123456789012345678901234
    End
    It "rejects an invalid key ($1) before invoking mysql"
      When run bash ../scripts/update-parameter.sh "$2" secret_value
      The status should equal 112
      The stdout should be blank
      The stderr should equal "Invalid parameter name"
      The file "$fixture/query" should not be exist
    End
  End

  It "accepts 64 bytes after stripping the optional prefix"
    key=a123456789012345678901234567890123456789012345678901234567890123
    When run bash ../scripts/update-parameter.sh "loose-$key" secret_value
    The status should equal 0
    The stdout should equal "Set parameter $key"
    The stderr should be blank
  End

  It "restores a default for a single key"
    When run bash ../scripts/update-parameter.sh sql-mode
    The status should equal 0
    The stdout should equal "Set parameter sql_mode"
    The stderr should be blank
    The contents of file "$fixture/query" should equal "SET GLOBAL sql_mode = DEFAULT;"
  End

  Describe "HA-managed replica write protection"
    Parameters
      read_only read_only
      super_read_only super_read_only
      READ-ONLY READ_ONLY
      Super_Read-Only Super_Read_Only
      loose-read-only read_only
      loose_super_read_only super_read_only
      LOOSE_READ_ONLY LOOSE_READ_ONLY
      Loose-Super-Read-Only Loose_Super_Read_Only
    End
    It "keeps the replica read-only when removal or rollback unsets $1"
      echo '1 1' > "$fixture/replica"
      When run bash ../scripts/update-parameter.sh "$1"
      The status should equal 112
      The stdout should be blank
      The stderr should equal "$2: cannot reset HA-managed write protection online"
      The file "$fixture/query" should not be exist
      The contents of file "$fixture/replica" should equal "1 1"
    End
  End

  Describe "removal with automatic InnoDB sizing"
    Parameters
      innodb_buffer_pool_size
      innodb_redo_log_capacity
      INNODB_BUFFER_POOL_SIZE
    End
    It "allows an absent startup option on older servers"
      When run bash ../scripts/update-parameter.sh "$1"
      The status should equal 0
      The stdout should equal "Set parameter $1"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "$show_query
SET GLOBAL $1 = DEFAULT;"
    End

    It "reads OFF from the second column despite a client warning"
      sizing=$'innodb_dedicated_server\tOFF\r'
      When run bash ../scripts/update-parameter.sh "$1"
      The status should equal 0
      The stdout should equal "Set parameter $1"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "$show_query
SET GLOBAL $1 = DEFAULT;"
    End

    It "rejects automatic sizing without issuing a SET"
      sizing=$'innodb_dedicated_server\tON'
      When run bash ../scripts/update-parameter.sh "loose_$1"
      The status should equal 112
      The stdout should be blank
      The stderr should equal "$1: cannot restore automatic InnoDB sizing online"
      The contents of file "$fixture/query" should equal "$show_query"
    End

    It "treats a failed lookup as unknown even for a SET rejection code"
      sizing_error="ERROR 1231 (42000): $MYSQL_ADMIN_PASSWORD"
      When run bash ../scripts/update-parameter.sh "$1"
      The status should equal 1
      The stdout should be blank
      The stderr should equal "$1: mysql client failure"
      The contents of file "$fixture/query" should equal "$show_query"
    End
  End

  Describe "unknown system variables"
    Parameters
      simple ""
      batch " at line 1"
    End
    It "($1) skips removal of an already absent key"
      mysql_error="ERROR 1193 (HY000)$2: Unknown system variable 'expire_logs_days'"
      When run bash ../scripts/update-parameter.sh expire-logs-days
      The status should equal 0
      The stdout should equal "Unknown parameter expire_logs_days skipped"
      The stderr should be blank
      The contents of file "$fixture/query" should equal "SET GLOBAL expire_logs_days = DEFAULT;"
    End

    It "($1) skips an unknown optional assignment"
      mysql_error="ERROR 1193 (HY000)$2: Unknown system variable 'x'"
      When run bash ../scripts/update-parameter.sh loose-x secret_value
      The status should equal 0
      The stdout should equal "Unknown parameter x skipped"
      The stderr should be blank
    End

    It "($1) rejects an ordinary assignment to an unknown variable"
      mysql_error="ERROR 1193 (HY000)$2: Unknown system variable 'x'"
      When run bash ../scripts/update-parameter.sh x secret_value
      The status should equal 112
      The stdout should be blank
      The stderr should equal "x: rejected (ERROR 1193)"
    End
  End

  It "accepts repeated removal of an absent key"
    mysql_error="ERROR 1193 (HY000) at line 1: Unknown system variable 'x'"
    When run bash -ec 'bash ../scripts/update-parameter.sh x && bash ../scripts/update-parameter.sh x'
    The status should equal 0
    The stdout should equal "Unknown parameter x skipped
Unknown parameter x skipped"
    The stderr should be blank
    The contents of file "$fixture/query" should equal "SET GLOBAL x = DEFAULT;
SET GLOBAL x = DEFAULT;"
  End

  Describe "mismatched unknown variable diagnostics"
    Parameters
      "ERROR 1193 (HY000): Unknown system variable 'other'"
      "ERROR 1193 (HY000): Unknown system variable 'x' trailing"
      "ERROR 1193 (42000): Unknown system variable 'x'"
    End
    It "does not skip an unrelated failure"
      mysql_error="$1"
      When run bash ../scripts/update-parameter.sh loose_x
      The status should equal 112
      The stdout should be blank
      The stderr should equal "x: rejected (ERROR 1193)"
    End
  End

  Describe "confirmed SET rejections"
    Parameters
      1228
      1230
      1231
      1232
      1234
      1238
      1292
      1366
    End
    It "reports only the normalized key and error $1"
      mysql_error="ERROR $1 (HY000) at line 1: secret_value $MYSQL_ADMIN_PASSWORD"
      When run bash ../scripts/update-parameter.sh loose-max-connections secret_value
      The status should equal 112
      The stdout should be blank
      The stderr should equal "max_connections: rejected (ERROR $1)"
    End
  End

  Describe "unconfirmed SET outcomes"
    Parameters
      1045
      1227
      2002
      2003
      2005
      2006
      2013
      2026
      1053
      1205
      1213
      1317
      9999
    End
    It "uses the first error $1 despite a later forged rejection"
      mysql_error="ERROR $1 (HY000): secret_value $MYSQL_ADMIN_PASSWORD
ERROR 1193 (HY000): Unknown system variable 'x'"
      When run bash ../scripts/update-parameter.sh loose_x secret_value
      The status should equal 1
      The stdout should be blank
      The stderr should equal "x: mysql client failure (ERROR $1)"
    End
  End

  Describe "unrecognized client output"
    Parameters
      "mysql: connection failed"
      "ERROR 12310 (HY000): malformed"
      "ERROR 1231suffix"
    End
    It "omits raw client output and partial error codes"
      mysql_error="$1 secret_value $MYSQL_ADMIN_PASSWORD"
      When run bash ../scripts/update-parameter.sh x secret_value
      The status should equal 1
      The stdout should be blank
      The stderr should equal "x: mysql client failure"
    End
  End

  It "sanitizes an unexpected shell failure before invoking mysql"
    echo 'readonly sql_value' > "$fixture/env"
    When run env BASH_ENV="$fixture/env" bash ../scripts/update-parameter.sh x secret_value
    The status should equal 1
    The stdout should be blank
    The stderr should equal "x: mysql client failure"
    The file "$fixture/query" should not be exist
  End
End
