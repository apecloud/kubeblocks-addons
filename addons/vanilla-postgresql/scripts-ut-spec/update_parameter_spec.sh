# shellcheck shell=sh

Describe 'update vanilla postgresql parameter'
  Include ../reloader/update-parameter.sh

  setup() {
    tmp=$(mktemp -d) || return 1
    unset PGHOST PGPORT POSTGRESQL_PORT_NUMBER PGDATABASE POSTGRES_DB PGCONNECT_TIMEOUT
    export POSTGRES_USER=postgres POSTGRES_PASSWORD=sentinel-password
    alter_rc=0 alter_error='' reload_rc=0 result=t
    tab=$(printf '\t')
    cr=$(printf '\r')
    long_name=$(printf 'a%0127d' 0)
  }
  cleanup() { rm -rf "$tmp"; }
  BeforeEach 'setup'
  AfterEach 'cleanup'

  # Record each argument separately, including empty values. FD 3 must be closed.
  psql() {
    printf '%s\n' "$@" >> "$tmp/args"
    printf '%s\n' "$LC_ALL:$PGCONNECT_TIMEOUT:$PGPASSWORD" >> "$tmp/env"
    (printf 'sentinel-secret %s\n' "$PGPASSWORD" >&3) 2>/dev/null || :
    printf 'sentinel-secret %s\n' "$PGPASSWORD" >&2
    IFS= read -r query || return 1
    printf '%s\n' "$query" >> "$tmp/queries"
    case $query in
      'SELECT pg_reload_conf();')
        printf '%s\n' "$result"
        return "$reload_rc" ;;
      *)
        printf 'sentinel-secret %s\n' "$PGPASSWORD"
        printf '%s\n' "$alter_error" >&2
        return "$alter_rc" ;;
    esac
  }

  # Check exact output bytes and the number of calls even on rejected requests.
  check_result() {
    expected_rc=$1 diagnostic=$2 calls=$3
    shift 3
    : > "$tmp/queries"
    : > "$tmp/args"
    : > "$tmp/env"
    : > "$tmp/expected"
    if [ -n "$diagnostic" ]; then
      printf '%s\n' "$diagnostic" > "$tmp/expected"
    fi
    rc=0
    do_reload "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
    if [ "$rc" != "$expected_rc" ] || [ -s "$tmp/out" ] ||
        [ "$(wc -l < "$tmp/queries")" -ne "$calls" ] ||
        [ "$(wc -c < "$tmp/err")" -gt 200 ] ||
        ! cmp -s "$tmp/expected" "$tmp/err"; then
      printf 'Unexpected update result for case %s (status %s, expected %s)\n' "$diagnostic" "$rc" "$expected_rc" >&2
      return 1
    fi
  }

  connection_args() {
    printf '%s\n' -XqAt -h "${PGHOST:-localhost}" -p "${PGPORT:-${POSTGRESQL_PORT_NUMBER:-5432}}" \
      -U "$POSTGRES_USER" -d "${PGDATABASE:-${POSTGRES_DB:-postgres}}" -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate
  }

  check_sql() {
    statement=$1
    shift
    {
      connection_args
      printf '%s\n' "$@"
      connection_args
    } > "$tmp/expected"
    cmp "$tmp/expected" "$tmp/args" || return 1
    printf '%s\n' "$statement" 'SELECT pg_reload_conf();' > "$tmp/expected"
    cmp "$tmp/expected" "$tmp/queries" || return 1
    printf 'C:%s:sentinel-password\n' "${PGCONNECT_TIMEOUT:-10}" "${PGCONNECT_TIMEOUT:-10}" > "$tmp/expected"
    cmp "$tmp/expected" "$tmp/env"
  }

  check_reset() {
    check_result 0 '' 2 "$@" || return 1
    check_sql 'ALTER SYSTEM RESET :"name";' -v "name=$1"
  }

  check_scalar() {
    check_result 0 '' 2 "$1" "$2" || return 1
    check_sql "ALTER SYSTEM SET :\"name\" TO :'value';" -v "name=$1" -v "value=${3-$2}"
  }

  check_list() {
    check_result 0 '' 2 "$1" "$2" || return 1
    key=$1
    shift 2
    sql='ALTER SYSTEM SET :"name" TO '
    sep='' i=0
    for element in "$@"; do
      shift
      i=$((i + 1))
      sql="$sql$sep:'item_$i'"
      sep=', '
      set -- "$@" -v "item_$i=$element"
    done
    check_sql "$sql;" -v "name=$key" "$@"
  }

  resets() {
    for key in commit_delay pg_stat_statements.max shared_preload_libraries; do
      check_reset "$key" || return 1
    done
  }
  It 'resets a missing value for ordinary, extension and list parameters'
    When call resets
    The status should be success
  End

  scalar_values() {
    check_scalar work_mem 64MB || return 1
    check_scalar DateStyle "'ISO,YMD'" ISO,YMD || return 1
    check_scalar autovacuum_naptime "'15s'" 15s || return 1
    check_scalar archive_command "'/bin/true'" /bin/true || return 1
    check_scalar archive_command "''" '' || return 1
    for value in '' DEFAULT null "cp '%p' \"a\new\target\"" '"; DROP ROLE postgres; -- :name' 'a  b'; do
      check_scalar archive_command "$value" || return 1
    done
    check_scalar _ext.key-1 'a:b'
  }
  It 'binds scalars literally after removing one pair of template quotes'
    When call scalar_values
    The status should be success
  End

  connections() {
    POSTGRES_USER=supabase_admin
    result="t$cr"
    check_reset work_mem || return 1
    POSTGRES_DB=maintenance POSTGRESQL_PORT_NUMBER=5433
    check_reset work_mem || return 1
    PGHOST=/tmp PGPORT=6543 PGDATABASE=custom PGCONNECT_TIMEOUT=5
    check_reset work_mem
  }
  It 'uses postgres for supabase_admin and respects connection overrides'
    When call connections
    The status should be success
  End

  lists() {
    check_list shared_preload_libraries "'pg_stat_statements,auto_explain'" pg_stat_statements auto_explain || return 1
    check_list shared_preload_libraries "'pg_stat_statements, pgaudit, plpgsql, plpgsql_check, pg_cron, pg_net, pgsodium, timescaledb, auto_explain, pg_tle, plan_filter'" \
      pg_stat_statements pgaudit plpgsql plpgsql_check pg_cron pg_net pgsodium timescaledb auto_explain pg_tle plan_filter || return 1
    check_list search_path "'\"\$user\", public'" '$user' public || return 1
    check_list SEARCH_PATH '"my,schema", "a""b"' 'my,schema' 'a"b' || return 1
    check_list search_path DEFAULT DEFAULT || return 1
    check_list search_path null null || return 1
    for key in local_preload_libraries session_preload_libraries output_plugin_libraries temp_tablespaces unix_socket_directories; do
      check_list "$key" " a$tab, b " a b || return 1
    done
  }
  It 'binds each quoted list item separately, including the Supabase default'
    When call lists
    The status should be success
  End

  empty_lists() {
    check_scalar search_path '' || return 1
    check_reset local_preload_libraries '' || return 1
    check_reset session_preload_libraries "''" || return 1
    check_reset output_plugin_libraries '  ' || return 1
    check_reset temp_tablespaces '' || return 1
    for key in shared_preload_libraries unix_socket_directories; do
      for value in '' "''" '   '; do
        check_result 112 "$key: empty list value is not supported via ALTER SYSTEM" 0 "$key" "$value" || return 1
      done
    done
  }
  It 'handles empty lists without creating an empty library name'
    When call empty_lists
    The status should be success
  End

  invalid_lists() {
    for value in 'a,,b' 'a, ,b' '"unclosed' 'a,' ',b' '"a"b' '""' 'a b' 'a
b'; do
      check_result 112 'search_path: invalid list syntax for PostgreSQL parameter' 0 search_path "$value" || return 1
    done
    check_result 112 'shared_preload_libraries: invalid list syntax for PostgreSQL parameter' 0 shared_preload_libraries 'a,,b'
  }
  It 'rejects malformed lists before running psql'
    When call invalid_lists
    The status should be success
  End

  invalid_args() {
    check_result 112 'missing parameter name' 0 || return 1
    check_result 112 'missing parameter name' 0 '' || return 1
    for key in 'two words' "a${tab}b" '非ASCII' '1key' '-key' '.key' 'password=sentinel-secret' "${long_name}b" 'a
b'; do
      check_result 112 'invalid parameter name' 0 "$key" || return 1
    done
    extra='work_mem: expected a parameter name and an optional value'
    check_result 112 "$extra" 0 work_mem 64MB secret-extra || return 1
    check_result 112 "$extra" 0 work_mem '' ''
  }
  It 'never echoes invalid names or extra arguments'
    When call invalid_args
    The status should be success
  End

  missing_user() {
    unset POSTGRES_USER
    check_result 1 'work_mem: missing PostgreSQL user configuration' 0 work_mem || return 1
    POSTGRES_USER=''
    check_result 1 'work_mem: missing PostgreSQL user configuration' 0 work_mem
  }
  It 'requires the configured PostgreSQL user'
    When call missing_user
    The status should be success
  End

  rejected() {
    alter_rc=3
    for code in 42704 22023 22P02 55P02 42601 42602 42804 42939 0A000 25001 25006; do
      alter_error="WARNING:  01000
错误:  $code"
      check_result 112 "work_mem: PostgreSQL rejected ALTER SYSTEM (SQLSTATE $code)" 1 work_mem sentinel-secret || return 1
    done
  }
  It 'allows rollback only for confirmed pre-write SQLSTATEs'
    When call rejected
    The status should be success
  End

  uncertain() {
    alter_rc=3
    for code in 42501 53100 55P03 57014 58030 F0000 F0001 XX000 42P01; do
      alter_error="ERROR: $code"
      check_result 1 "$long_name: ALTER SYSTEM failed with uncertain state (SQLSTATE $code)" 1 "$long_name" || return 1
    done
  }
  It 'pauses for file access and other uncertain errors within the 200 byte budget'
    When call uncertain
    The status should be success
  End

  unconfirmed() {
    alter_rc=2
    for alter_error in '' 'FATAL:  57P01'; do
      check_result 1 'work_mem: PostgreSQL connection failed during ALTER SYSTEM' 1 work_mem || return 1
    done
    message='work_mem: ALTER SYSTEM failed with unconfirmed PostgreSQL error'
    alter_rc=3
    for alter_error in '' 'ERROR:  22a02' 'ERROR:  2 223' 'ERROR:  22023 extra' 'ERROR:  220231' 'NOTICE:  00000' 'NOTICE:  02000'; do
      check_result 1 "$message" 1 work_mem || return 1
    done
    alter_error='ERROR:  22023'
    for alter_rc in 1 112 126 127 143; do
      check_result 1 "$message" 1 work_mem || return 1
    done
  }
  It 'does not pass through unconfirmed errors or client status codes'
    When call unconfirmed
    The status should be success
  End

  interrupted() (
    apply_change() { unset missing; printf '%s' "$missing"; }
    check_result 1 'work_mem: unexpected internal error during parameter update' 0 work_mem || exit 1
    is_safe_param_name() { unset missing; printf '%s' "$missing"; }
    check_result 1 'unexpected internal error during parameter update' 0 work_mem
  )
  It 'detects unexpected nounset exits even if the shell reports success'
    When call interrupted
    The status should be success
  End

  reload_failures() {
    prefix='work_mem: ALTER SYSTEM committed;'
    reload_rc=3
    check_result 1 "$prefix pg_reload_conf query failed" 2 work_mem || return 1
    reload_rc=0 result=f
    check_result 1 "$prefix pg_reload_conf returned false" 2 work_mem || return 1
    for result in '' 'sentinel-secret' 't
' 't
extra'; do
      check_result 1 "$prefix invalid pg_reload_conf result" 2 work_mem || return 1
    done
  }
  It 'pauses after a committed write if reload is not confirmed'
    When call reload_failures
    The status should be success
  End
End

Describe 'parameter updates with a local PostgreSQL instance'
  missing_server() { ! command -v initdb >/dev/null || ! command -v pg_ctl >/dev/null; }
  Skip if 'initdb or pg_ctl unavailable' missing_server

  live_update() {
    "$SHELLSPEC_SHELL" ../reloader/update-parameter.sh "$@"
  }

  expect_error() {
    expected=$1
    pattern=$2
    shift 2
    rc=0
    live_update "$@" 2>"$tmp/error" || rc=$?
    [ "$rc" = "$expected" ] && grep -Fq "$pattern" "$tmp/error"
  }

  live_test() (
    tmp=$(mktemp -d /tmp/vpg-test-XXXXXX) || exit 1
    export LC_ALL=C PGHOST="$tmp" PGPORT=5432 PGDATABASE=postgres POSTGRES_USER=postgres
    export PGDATA="$tmp/data"
    unset __SOURCED__ PGHOSTADDR PGSERVICE
    trap '
      chmod u+w "$PGDATA" 2>/dev/null || :
      if [ -f "$PGDATA/postmaster.pid" ]; then
        pg_ctl -m immediate -w stop >/dev/null || exit 1
      fi
      rm -rf "$tmp"
    ' EXIT
    initdb --locale=C -U postgres -A trust >/dev/null || exit 1
    printf "listen_addresses = ''\nunix_socket_directories = '%s'\nport = 5432\n" "$tmp" >> "$PGDATA/postgresql.conf"
    pg_ctl -l "$tmp/server.log" -w start >/dev/null || exit 1
    live_update shared_preload_libraries "'pg_stat_statements,auto_explain'" || exit 1
    pg_ctl -l "$tmp/server.log" -w restart >/dev/null || exit 1
    [ "$(psql -XAt -U postgres -c 'SHOW shared_preload_libraries')" = 'pg_stat_statements, auto_explain' ] || exit 1
    live_update search_path "'\"\$user\", public'" || exit 1
    [ "$(psql -XAt -U postgres -c 'SHOW search_path')" = '"$user", public' ] || exit 1
    live_update local_preload_libraries '' || exit 1
    [ "$(psql -XAt -U postgres -c 'SELECT 1')" = 1 ] || exit 1
    expect_error 112 '42704' nonexistent_parameter test || exit 1
    expect_error 112 'PostgreSQL rejected' commit_delay bad_int || exit 1
    chmod u-w "$PGDATA" || exit 1
    expect_error 1 'uncertain state (SQLSTATE 42501)' commit_delay 20 || exit 1
    chmod u+w "$PGDATA" || exit 1
  )

  It 'restarts with both libraries, reconnects and distinguishes rejection from read-only storage'
    When call live_test
    The status should be success
    The output should be blank
    The error should be blank
  End
End
