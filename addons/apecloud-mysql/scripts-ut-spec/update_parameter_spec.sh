# shellcheck shell=sh

Describe 'MySQL parameter updates'
  script=../reloader/update-parameter.sh
  sizing_query="SHOW GLOBAL VARIABLES WHERE Variable_name = 'innodb_dedicated_server';"

  setup_mysql() {
    sandbox=$(mktemp -d) || return 1
    export SQL_LOG="$sandbox/sql"
    export MYSQL_ROOT_USER='mock user' MYSQL_ROOT_PASSWORD='mock password'
    export MYSQL_PORT='tcp://service.invalid:1234'
    export SET_RESULT='' SET_STATUS=0 SHOW_RESULT='' SHOW_STATUS=0
    cat > "$sandbox/mysql" <<'MYSQL'
#!/bin/sh
[ "$#" = 7 ] && [ "$1" = "--user=$MYSQL_ROOT_USER" ] &&
  [ "$2" = "--password=$MYSQL_ROOT_PASSWORD" ] && [ "$3" = --host=127.0.0.1 ] &&
  [ "$4" = -P ] && [ "$5" = 3306 ] && [ "$6" = -NBe ] || exit 99
printf '%s\n' "$7" >> "$SQL_LOG"
if (printf 'leaked diagnostic\n' >&3) 2>/dev/null; then exit 99; fi
printf 'mysql: [Warning] Using a password on the command line interface can be insecure.\n' >&2
case "$7" in
  SHOW*) printf '%b' "$SHOW_RESULT"; exit "$SHOW_STATUS" ;;
  *) printf '%b' "$SET_RESULT" >&2; exit "$SET_STATUS" ;;
esac
MYSQL
    chmod +x "$sandbox/mysql"
    runner=$(command -v "$SHELLSPEC_SHELL")
  }
  cleanup_mysql() { rm -rf "$sandbox"; }
  Before 'setup_mysql'
  After 'cleanup_mysql'

  # Compare raw files so that extra lines and trailing newlines cannot go unnoticed.
  check_update() {
    expected_status=$1 expected_error=$2 expected_sql=$3
    shift 3
    : > "$SQL_LOG"
    actual_status=0
    PATH="$sandbox" "$runner" "$script" "$@" > "$sandbox/out" 2> "$sandbox/err" || actual_status=$?
    if [ "$actual_status" != "$expected_status" ]; then
      echo "expected status $expected_status, got $actual_status" >&2
      return 1
    fi
    [ ! -s "$sandbox/out" ] || return 1
    if [ -n "$expected_error" ]; then
      [ "$(wc -c < "$sandbox/err")" -le 200 ] || return 1
      printf '%s\n' "$expected_error" | cmp -s - "$sandbox/err" || return 1
    else
      [ ! -s "$sandbox/err" ] || return 1
    fi
    if [ -n "$expected_sql" ]; then
      printf '%s\n' "$expected_sql" | cmp -s - "$SQL_LOG"
    else
      [ ! -s "$SQL_LOG" ]
    fi
  }

  Context 'SQL values'
    Parameters
      max-connections 200 max_connections 200
      long_query_time 0.05 long_query_time 0.05
      amount -.5 amount -.5
      amount -42 amount -42
      max_join_size 18446744073709547520 max_join_size 18446744073709547520
      innodb_redo_log_capacity 512M innodb_redo_log_capacity 536870912
      loose_audit_log_buffer_size 1Mb audit_log_buffer_size 1048576
      net_buffer_length 08K net_buffer_length 8192
      innodb_buffer_pool_size 2G innodb_buffer_pool_size 2147483648
      size 1T size 1099511627776
      size 000kb size 0
      size 9007199254740991K size 9223372036854774784
      size 9007199254740992KB size '9007199254740992 * 1024'
      size 8796093022208m size '8796093022208 * 1048576'
      size 99999999999999999999G size '99999999999999999999 * 1073741824'
      size 008388608tb size '8388608 * 1099511627776'
      loose-consensus-election-timeout 2000 consensus_election_timeout 2000
      validate_password.policy MEDIUM validate_password.policy "'MEDIUM'"
      init_connect '' init_connect "''"
      sql_mode DEFAULT sql_mode "'DEFAULT'"
      flag ON flag "'ON'"
      flag OFF flag "'OFF'"
      flag NULL flag "'NULL'"
      flag 1. flag "'1.'"
      flag - flag "'-'"
      flag 1.2.3 flag "'1.2.3'"
      flag -1M flag "'-1M'"
    End
    It "encodes $1 with value $2"
      SET_RESULT='ignored client output'
      When call check_update 0 '' "SET GLOBAL $3 = $4;" "$1" "$2"
      The status should be success
    End
  End

  It 'escapes quotes and backslashes and preserves whitespace and final newlines'
    value="1; DROP USER 'root'; -- \\  *
"
    expected="SET GLOBAL init_connect = '1; DROP USER ''root''; -- \\\\  *
';"
    When call check_update 0 '' "$expected" init_connect "$value"
    The status should be success
  End

  invalid_arguments() {
    check_update 112 'missing parameter name' '' || return 1
    check_update 112 'missing parameter name' '' '' value extra || return 1
    for name in '0a' 'a b' 'a;b' "a'b" 'a..b' 'a.' 'a.1b' a.b.c loose_ loose_123 \
        '密码' 'password=mock-secret' "$(printf 'bad\nname')" "$(printf '%0129d' 0 | tr 0 a)"; do
      check_update 112 'invalid parameter name' '' "$name" value extra || return 1
    done
    key=$(printf '%0128d' 0 | tr 0 a)
    check_update 112 "$key: expected a parameter name and an optional value" '' "$key" 200 extra
  }
  It 'validates names before counting surplus arguments and never echoes unsafe input'
    When call invalid_arguments
    The status should be success
  End

  It 'handles a missing mysql executable'
    rm "$sandbox/mysql"
    When call check_update 1 'max_connections: mysql client is not available' '' max_connections 200
    The status should be success
  End

  It 'resets an omitted key without querying sizing mode'
    When call check_update 0 '' 'SET GLOBAL max_user_connections = DEFAULT;' max_user_connections
    The status should be success
  End

  sizing_cases() {
    for key in innodb_buffer_pool_size innodb_redo_log_capacity; do
      for SHOW_RESULT in '' 'innodb_dedicated_server\tOFF\n' 'innodb_dedicated_server\t0\n'; do
        check_update 0 '' "$sizing_query
SET GLOBAL $key = DEFAULT;" "$key" || return 1
      done
      SHOW_RESULT='innodb_dedicated_server\tON\n'
      check_update 112 "$key: cannot restore automatic InnoDB sizing online" "$sizing_query" "$key" || return 1
    done
  }
  It 'checks automatic sizing only for the two affected removals'
    When call sizing_cases
    The status should be success
  End

  Context 'failed sizing probes'
    Parameters
      'ERROR 1227 (42000): access denied' 112 ' (ERROR 1227)'
      'ERROR 2013 (HY000): mock password' 1 ' (ERROR 2013)'
      'unclassified failure' 1 ''
    End
    It "classifies sizing query failure $1 without issuing SET"
      SHOW_RESULT=$1 SHOW_STATUS=1
      When call check_update "$2" "innodb_buffer_pool_size: cannot determine InnoDB sizing mode$3" "$sizing_query" innodb_buffer_pool_size
      The status should be success
    End
  End

  unknown_variable() {
    SET_STATUS=1
    SET_RESULT="ERROR 1193 (HY000) at line 1: Unknown system variable 'unknown_var'\r\n"
    check_update 0 '' 'SET GLOBAL unknown_var = DEFAULT;' unknown-var || return 1
    check_update 0 '' 'SET GLOBAL unknown_var = 1;' loose_unknown_var 1 || return 1
    rejected='MySQL rejected parameter update (ERROR 1193)'
    check_update 112 "unknown_var: $rejected" 'SET GLOBAL unknown_var = 1;' unknown_var 1 || return 1
    check_update 112 "other: $rejected" 'SET GLOBAL other = DEFAULT;' other || return 1
    SET_RESULT="ERROR 1193 (HY000): Unknown system variable 'unknown_var' extra"
    check_update 112 "loose_unknown_var: $rejected" 'SET GLOBAL unknown_var = 1;' loose_unknown_var 1
  }
  It 'skips only exact 1193 matches on removal or loose assignments'
    When call unknown_variable
    The status should be success
  End

  check_codes() {
    status=$1 message=$2
    shift 2
    SET_STATUS=1
    for code do
      SET_RESULT="ERROR $code (HY000): mock password, secret-value\nERROR 1231 (HY000): ignored"
      check_update "$status" "init_connect: $message (ERROR $code)" \
        "SET GLOBAL init_connect = 'secret-value';" init_connect secret-value || return 1
    done
  }
  It 'reports only the first error code for deterministic rejections'
    When call check_codes 112 'MySQL rejected parameter update' 1064 1115 1193 1210 1221 1227 1228 1229 1230 1231 1232 1235 1238 1273 1286 1289 1298 1366 1406 1621 1788 3111 3630
    The status should be success
  End
  It 'pauses on connection, authentication, timeout and unclassified errors'
    When call check_codes 1 'MySQL parameter update failed' 2002 2003 2006 2013 2026 1040 1044 1045 1053 1205 1317 1105 1213 3169 123456
    The status should be success
  End

  Context 'unclassified client errors'
    Parameters
      'client crash: mock password'
      'ERROR 1234567 (HY000): secret-value'
      'ERROR 1231x (HY000): secret-value'
    End
    It 'maps client exit 112 without a valid error header to unknown'
      SET_STATUS=112 SET_RESULT=$1
      When call check_update 1 'flag: MySQL client execution failed' 'SET GLOBAL flag = 1;' flag 1
      The status should be success
    End
  End
  unexpected_exit() (
    __SOURCED__=1
    . "$script"
    # Simulate an internal interruption before client execution.
    command() { exit 112; }
    update_parameter flag 1
  )
  It 'overrides an unexpected internal exit with one sanitized diagnostic'
    When call unexpected_exit
    The status should eq 1
    The output should be blank
    The error should eq 'flag: unexpected internal error during parameter update'
  End
End
