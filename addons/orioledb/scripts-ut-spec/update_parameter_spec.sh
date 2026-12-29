# shellcheck shell=sh

Describe 'OrioleDB parameter updates'
  setup() {
    tmp=$(mktemp -d) || return
    export tmp LC_ALL=C
    unset PGHOST PGHOSTADDR PGPORT PGDATABASE POSTGRES_DB POSTGRESQL_PORT_NUMBER \
      PGSERVICE PGOPTIONS PGPASSFILE PGCONNECT_TIMEOUT __SOURCED__
    export POSTGRES_USER=test_user POSTGRES_PASSWORD=test_password
    export ALTER_RC=0 ALTER_ERROR='' RELOAD_RC=0 ANSWER='t\n'
    nl='
'
    cr=$(printf '\r')
    tab=$(printf '\t')
    long_name=$(printf '%0128d' 0 | tr 0 a)
    cat >"$tmp/psql" <<'STUB'
#!/bin/sh
set -eu
printf '%s\0' "$@" >>"$tmp/args"
printf '%s\n' "sentinel-secret $PGPASSWORD" >&2
(printf '%s\n' "sentinel-secret $PGPASSWORD" >&3) 2>/dev/null || :
[ "$PGPASSWORD" = "${POSTGRES_PASSWORD-}" ] && [ "$PGCONNECT_TIMEOUT" = 10 ] || exit 99
IFS= read -r sql
printf '%s\n' "$sql" >>"$tmp/sql"
case "$sql" in
  'SELECT pg_reload_conf();')
    printf '%b' "$ANSWER"
    exit "$RELOAD_RC" ;;
  *)
    printf 'sentinel-secret %s\n' "$PGPASSWORD"
    printf '%s\n' "$ALTER_ERROR" >&2
    exit "$ALTER_RC" ;;
esac
STUB
    chmod +x "$tmp/psql"
  }

  cleanup() {
    rm -rf "${tmp:?}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  invoke() {
    "$SHELLSPEC_SHELL" ../reloader/update-parameter.sh "$@"
  }

  # Compare the raw streams, including the final newline and any extra lines.
  expect_result() {
    expected_rc=$1
    diagnostic=$2
    shift 2
    rc=0
    invoke "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
    [ "$rc" = "$expected_rc" ] || { echo "expected $expected_rc, got $rc" >&2; return 1; }
    [ ! -s "$tmp/out" ] && [ "$(wc -c <"$tmp/err")" -le 200 ] || return 1
    if [ -n "$diagnostic" ]; then
      printf '%s\n' "$diagnostic" | cmp -s - "$tmp/err"
    else
      [ ! -s "$tmp/err" ]
    fi
  }

  stub_result() {
    calls=$1
    shift
    : >"$tmp/args"
    : >"$tmp/sql"
    expect_result "$@" || return 1
    [ "$(wc -l <"$tmp/sql")" -eq "$calls" ] || return 1
    [ "$calls" -gt 0 ] || [ ! -s "$tmp/args" ]
  }

  expected_args() {
    printf '%s\0' -w -XqAt -h localhost -p 5432 -U test_user -d postgres \
      -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@"
  }

  check_binding() {
    statement=$1
    key=$2
    raw=$3
    shift 3
    case "$statement" in
      *RESET*) stub_result 2 0 '' "$key" || return 1 ;;
      *) stub_result 2 0 '' "$key" "$raw" || return 1 ;;
    esac
    printf '%s\n' "$statement" 'SELECT pg_reload_conf();' | cmp -s - "$tmp/sql" || return 1
    { expected_args -v "name=$key" "$@"; expected_args; } | cmp -s - "$tmp/args"
  }

  scalar() {
    check_binding "ALTER SYSTEM SET :\"name\" TO :'value';" "$1" "$2" -v "value=${3-$2}"
  }

  Describe 'psql contract'
    use_stub() {
      export PATH="$tmp:$PATH"
    }
    BeforeEach 'use_stub'

    resets() {
      for key in commit_delay orioledb.main_buffers shared_preload_libraries temp_tablespaces; do
        check_binding 'ALTER SYSTEM RESET :"name";' "$key" '' || return 1
      done
    }
    It 'resets omitted values without a value binding'
      When run resets
      The status should be success
    End

    scalars() {
      scalar work_mem 64MB || return 1
      scalar orioledb.undo_buffers 256MB || return 1
      scalar log_min_duration_statement -1 || return 1
      scalar auto_explain.log_min_duration 1 || return 1
      scalar _ext.key-1 '; DROP ROLE postgres; -- :name' || return 1
      for raw in '' DEFAULT null "a$nl" "'/archive/a' && cp '%p' '/archive/b'" \
        "cp '%p' \"a\new\target\"" "'abc\'" "'not closed"; do
        scalar archive_command "$raw" || return 1
      done
      unset POSTGRES_PASSWORD
      scalar archive_command /bin/true
    }
    It 'preserves raw scalars and empty values as single arguments'
      When run scalars
      The status should be success
    End

    literals() {
      scalar autovacuum_naptime "'15s'" 15s || return 1
      scalar archive_command "''" '' || return 1
      scalar datestyle "'ISO,YMD'" ISO,YMD || return 1
      scalar archive_command "'cp ''%p'' ''/archive dir/%f'''" "cp '%p' '/archive dir/%f'" || return 1
      scalar archive_command "'cp \"%p\" \"/archive\040dir/%f\"'" 'cp "%p" "/archive dir/%f"' || return 1
      scalar application_name "'a''b\\\\c\td'" "a'b\c${tab}d" || return 1
      scalar application_name "'a\'b\z\b\f\r\n\012'" "a'bz$(printf '\b\f\r')$nl$nl" || return 1
      scalar application_name "'\1\12\1014'" "$(printf '\001\nA4')"
    }
    It 'decodes complete PostgreSQL literals without losing trailing newlines'
      When run literals
      The status should be success
    End

    alias_call() {
      __SOURCED__=1
      . ../reloader/update-parameter.sh
      invoke() { do_reload "$@"; }
      scalar work_mem 64MB
    }
    It 'keeps the sourced do_reload entry point'
      When run alias_call
      The status should be success
    End

    lists() {
      one="ALTER SYSTEM SET :\"name\" TO :'item_1'"
      two="$one, :'item_2'"
      three="$two, :'item_3'"
      check_binding "$one;" shared_preload_libraries "'orioledb.so'" -v item_1=orioledb.so || return 1
      check_binding "$three;" shared_preload_libraries "'pg_stat_statements, auto_explain, orioledb'" \
        -v item_1=pg_stat_statements -v item_2=auto_explain -v item_3=orioledb || return 1
      check_binding "$two;" unix_socket_directories "'/tmp/UpperDir, /var/run/postgresql'" \
        -v item_1=/tmp/UpperDir -v item_2=/var/run/postgresql || return 1
      for key in local_preload_libraries session_preload_libraries output_plugin_libraries; do
        check_binding "$two;" "$key" 'Foo, "Bar"' -v item_1=Foo -v item_2=Bar || return 1
      done
      check_binding "$three, :'item_4';" search_path "'\"\$user\", Sales, \"ExactCase\", public'" \
        -v 'item_1=$user' -v item_2=sales -v item_3=ExactCase -v item_4=public || return 1
      check_binding "$two;" SEARCH_PATH '"my,schema", "a""b"' -v item_1=my,schema -v 'item_2=a"b' || return 1
      check_binding "$two;" temp_tablespaces "${tab}Sales, \"Sales\"" -v item_1=sales -v item_2=Sales || return 1
      check_binding "$one;" search_path '"DEFAULT"' -v item_1=DEFAULT || return 1
      check_binding "$one;" search_path DEFAULT -v item_1=default || return 1
      check_binding "$one;" search_path null -v item_1=null || return 1
      scalar search_path '' || return 1
      scalar search_path "''" ''
    }
    It 'binds list items separately and folds only unquoted SQL identifiers'
      When run lists
      The status should be success
    End

    invalid_inputs() {
      stub_result 0 112 'missing parameter name' || return 1
      stub_result 0 112 'missing parameter name' '' || return 1
      for key in 'bad key' "a$nl" "a$tab" 'aé' 1a -a .a 'password=secret' "${long_name}a"; do
        stub_result 0 112 'invalid parameter name' "$key" secret || return 1
      done
      msg='work_mem: expected a parameter name and an optional value'
      stub_result 0 112 "$msg" work_mem 64MB secret-extra || return 1
      stub_result 0 112 "$msg" work_mem '' '' || return 1
      for oct in 0 00 000 400; do
        stub_result 0 112 'work_mem: invalid NUL escape in PostgreSQL parameter value' \
          work_mem "'bad\\${oct}val'" || return 1
      done
    }
    It 'rejects unsafe input without calling psql or echoing it'
      When run invalid_inputs
      The status should be success
    End

    invalid_lists() {
      for key in shared_preload_libraries local_preload_libraries output_plugin_libraries \
        session_preload_libraries unix_socket_directories temp_tablespaces search_path; do
        for raw in '' "''" " $tab "; do
          if [ "$key" = search_path ] && [ "$raw" != " $tab " ]; then continue; fi
          stub_result 0 112 "$key: empty list value is not supported via ALTER SYSTEM" "$key" "$raw" || return 1
        done
      done
      for raw in 'a,,b' ',a' 'a,' '"unclosed' '"a"b' 'a"b' '""' "a$nl" "a$cr"; do
        stub_result 0 112 'search_path: invalid list syntax for PostgreSQL parameter' search_path "$raw" || return 1
      done
      stub_result 0 112 'shared_preload_libraries: invalid list syntax for PostgreSQL parameter' shared_preload_libraries a,,b
    }
    It 'rejects unsupported empty lists and malformed list syntax before writing'
      When run invalid_lists
      The status should be success
    End

    rejected() {
      ALTER_RC=3
      for state in 42704 22023 22P02 55P02 42601 42602 42804 42939 0A000 25001 25006; do
        ALTER_ERROR="DEBUG:  00000${nl}WARNING:  01000${nl}NOTICE: 02000${nl}错误:  $state$cr"
        stub_result 1 112 "work_mem: PostgreSQL rejected ALTER SYSTEM (SQLSTATE $state)" \
          work_mem "secret$nl" || return 1
      done
    }
    It 'returns 112 only for confirmed pre-write SQLSTATE rejections'
      When run rejected
      The status should be success
    End

    uncertain() {
      ALTER_RC=3
      for state in 42501 53100 55P03 57014 58030 F0000 F0001 XX000; do
        ALTER_ERROR="ERROR: $state"
        stub_result 1 1 "$long_name: ALTER SYSTEM failed with uncertain state (SQLSTATE $state)" \
          "$long_name" secret || return 1
      done
      msg='work_mem: ALTER SYSTEM failed with unconfirmed PostgreSQL error'
      for ALTER_ERROR in '' 'ERROR:  22023x' 'ERROR: 22p02' 'ERROR: 22023 extra' 'WARNING: 01000'; do
        stub_result 1 1 "$msg" work_mem secret || return 1
      done
      ALTER_ERROR='ERROR:  22023'
      for ALTER_RC in 1 126 127 112 115 119 143; do
        stub_result 1 1 "$msg" work_mem secret || return 1
      done
      ALTER_RC=2
      for ALTER_ERROR in 'connection refused' 'FATAL:  57P01'; do
        stub_result 1 1 'work_mem: PostgreSQL connection failed during ALTER SYSTEM' work_mem secret || return 1
      done
      POSTGRES_USER=''
      stub_result 0 1 'work_mem: missing PostgreSQL user configuration' work_mem secret || return 1
      unset POSTGRES_USER
      stub_result 0 1 'work_mem: missing PostgreSQL user configuration' work_mem secret
    }
    It 'normalizes ambiguous writes, child statuses and missing users to 1'
      When run uncertain
      The status should be success
    End

    reloads() {
      msg='work_mem: ALTER SYSTEM committed;'
      RELOAD_RC=3
      ALTER_ERROR='ERROR:  22023'
      stub_result 2 1 "$msg pg_reload_conf query failed" work_mem secret || return 1
      RELOAD_RC=0
      ANSWER='f\n'
      stub_result 2 1 "$msg pg_reload_conf returned false" work_mem secret || return 1
      for ANSWER in '' 'sentinel-secret' 't\n\n' 't\njunk' ' t'; do
        stub_result 2 1 "$msg invalid pg_reload_conf result" work_mem secret || return 1
      done
      ANSWER='t\r\n'
      stub_result 2 0 '' work_mem 64MB
    }
    It 'accepts only a confirmed reload and sanitizes post-write errors'
      When run reloads
      The status should be success
    End

    unexpected() {
      __SOURCED__=1
      . ../reloader/update-parameter.sh
      invoke() { update_parameter "$@"; }
      unquote_pg_conf_literal() { echo "$POSTGRES_PASSWORD" >&2; exit 115; }
      stub_result 0 1 'work_mem: unexpected internal error during parameter update' work_mem secret
    }
    It 'traps unexpected exits without leaking stderr or a reserved status'
      When run unexpected
      The status should be success
    End
  End

  missing_server() {
    ! command -v initdb >/dev/null || ! command -v pg_ctl >/dev/null
  }

  query() {
    psql -XqAtw -v ON_ERROR_STOP=1 -c "$1"
  }

  # SIGHUP is asynchronous. Open a fresh connection for each observation.
  await_value() {
    tries=0
    while [ "$tries" -lt 50 ]; do
      observed=$(query "$1") || return 1
      [ "$observed" != "$2" ] || return 0
      sleep 0.1
      tries=$((tries + 1))
    done
    echo "timed out waiting for $1" >&2
    return 1
  }

  live_postgres() (
    set -eu
    export PGDATA="$tmp/pgdata" PGHOST=127.0.0.1 PGUSER="$POSTGRES_USER" PGDATABASE=postgres
    PGPORT=$(ruby -rsocket -e 'puts TCPServer.new("127.0.0.1", 0).addr[1]')
    export PGPORT
    live_pw=$(ruby -rsecurerandom -e 'puts SecureRandom.hex(24)')
    (umask 077 && printf '%s\n' "$live_pw" >"$tmp/pwfile")
    initdb -U "$PGUSER" -E UTF8 --auth-local=scram-sha-256 --auth-host=scram-sha-256 \
      --pwfile="$tmp/pwfile" >/dev/null
    unlink "$tmp/pwfile"
    trap 'chmod u+w "$PGDATA" 2>/dev/null || :; pg_ctl -m immediate -w stop >/dev/null 2>&1 || :' EXIT
    cat >>"$PGDATA/postgresql.conf" <<'CONF'
archive_mode = 'on'
archive_command = 'cp ''%p'' ''/archive\040dir/%f'''
search_path = 'public'
CONF
    pg_ctl -l "$tmp/postgres.log" -o "-h 127.0.0.1 -k '' -p $PGPORT" -w start >/dev/null
    export POSTGRES_PASSWORD="$live_pw" PGPASSWORD="$live_pw"
    (
      export POSTGRES_PASSWORD="wrong-$live_pw"
      expect_result 1 'commit_delay: PostgreSQL connection failed during ALTER SYSTEM' commit_delay 20
    )
    cmd="cp '%p' '/archive dir/%f'"
    await_value 'SHOW archive_command' "$cmd"
    expect_result 0 '' shared_preload_libraries "'pg_stat_statements, auto_explain'"
    pg_ctl -l "$tmp/postgres.log" -w restart >/dev/null
    await_value 'SHOW shared_preload_libraries' 'pg_stat_statements, auto_explain'
    expect_result 0 '' archive_command /bin/true
    await_value 'SHOW archive_command' /bin/true
    expect_result 0 '' archive_command "'cp ''%p'' ''/archive\040dir/%f'''"
    await_value 'SHOW archive_command' "$cmd"

    query 'CREATE SCHEMA sales; CREATE SCHEMA "Sales"; CREATE SCHEMA "ExactCase";'
    schemas='SELECT current_schemas(false)'
    expect_result 0 '' search_path ''
    await_value "$schemas" '{}'
    expect_result 0 '' search_path 'Sales, "ExactCase", public'
    await_value "$schemas" '{sales,ExactCase,public}'
    expect_result 0 '' search_path '"Sales", "ExactCase", public'
    await_value "$schemas" '{Sales,ExactCase,public}'
    expect_result 0 '' search_path
    await_value "$schemas" '{public}'
    for key in temp_tablespaces local_preload_libraries; do
      expect_result 112 "$key: empty list value is not supported via ALTER SYSTEM" "$key" ''
    done
    expect_result 112 'nonexistent_guc: PostgreSQL rejected ALTER SYSTEM (SQLSTATE 42704)' nonexistent_guc bad
    expect_result 112 'commit_delay: PostgreSQL rejected ALTER SYSTEM (SQLSTATE 22023)' commit_delay bad
    expect_result 112 'archive_command: PostgreSQL rejected ALTER SYSTEM (SQLSTATE 22023)' archive_command "'bad\012'"
    chmod u-w "$PGDATA"
    expect_result 1 'commit_delay: ALTER SYSTEM failed with uncertain state (SQLSTATE 42501)' commit_delay 20
  )

  It 'persists lists across restart, restores literals and classifies real PostgreSQL failures'
    Skip if 'initdb or pg_ctl unavailable' missing_server
    When run live_postgres
    The status should be success
  End
End
