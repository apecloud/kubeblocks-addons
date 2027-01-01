# shellcheck shell=bash

Describe "PostgreSQL ALTER SYSTEM action"
  setup() {
    export POSTGRES_PASSWORD=test_pass POSTGRES_USER=test_user
    sql=$(mktemp)
    export sql
  }
  BeforeEach 'setup'
  AfterEach 'rm -f "$sql"'

  Mock psql
    printf '%s\n' "$@" > "$sql"
    cat >> "$sql"
    echo "${reload_result:-t}"
    exit "${psql_status:-0}"
  End

  It "binds a value through psql and stops on the first SQL error"
    When run sh ../reloader/update-parameter.sh work_mem 64MB
    The status should be success
    The contents of file "$sql" should include 'ON_ERROR_STOP=1'
    The contents of file "$sql" should include 'value=64MB'
    The contents of file "$sql" should include "ALTER SYSTEM SET :\"name\" TO :'value';"
    The contents of file "$sql" should include 'SELECT pg_reload_conf();'
  End

  It "resets just the requested variable"
    When run sh ../reloader/update-parameter.sh work_mem
    The status should be success
    The contents of file "$sql" should include 'ALTER SYSTEM RESET :"name";'
  End

  It "fails on a false reload result"
    export reload_result=f
    When run sh ../reloader/update-parameter.sh work_mem
    The status should be failure
    The error should include 'pg_reload_conf failed'
  End

  It "propagates a SQL rejection"
    export psql_status=3
    When run sh ../reloader/update-parameter.sh work_mem bad
    The status should be failure
    The error should include 'update failed'
  End
End
