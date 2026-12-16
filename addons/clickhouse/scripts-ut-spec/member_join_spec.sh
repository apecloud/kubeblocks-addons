# shellcheck shell=bash

Describe 'ClickHouse server memberJoin'
  sed -n '/^function server_is_ok/,/^# main$/p' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/member-join-functions.sh"
  Include "$SHELLSPEC_TMPBASE/member-join-functions.sh"

  setup() {
    export KB_JOIN_MEMBER_POD_NAME=ch-shard-0-1
    KB_JOIN_MEMBER_POD_FQDN=ch-shard-0-1.headless
    target=$KB_JOIN_MEMBER_POD_FQDN
    peer=ch-shard-0-10.headless
    export CLICKHOUSE_POD_FQDN_LIST="$target:9000,,$peer:9000"
    # Record host and SQL even for queries run in command substitutions.
    calls="$SHELLSPEC_TMPBASE/clickhouse-member-join.calls"
    : > "$calls"
    fail_sql=''
    list_db="select name from system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA','information_schema')"
    list_tables="SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc"
    show_db="SHOW CREATE DATABASE \`db1\` FORMAT TabSeparatedRaw"
    show_table="SHOW CREATE TABLE \`db1\`.\`events\` FORMAT TabSeparatedRaw"
    db_ddl='CREATE DATABASE db1'
    table_ddl="CREATE TABLE db1.events ENGINE=ReplicatedMergeTree('/tables/{uuid}', '{replica}')"
    inner_sql="SELECT uuid FROM system.tables WHERE database = 'db1' AND name = '.inner_id.mv-id'"
    check_db="SELECT count() FROM system.databases WHERE name='db1'"
    check_table="SELECT count() FROM system.tables WHERE database='db1' AND name='events'"
    create_table="CREATE TABLE db1.events ENGINE=ReplicatedMergeTree('/tables/table-id', '{replica}');"
    create_mv="CREATE MATERIALIZED VIEW db1.mv UUID 'mv-id' TO INNER UUID 'inner-id' AS SELECT * FROM db1.events;"
    locate="SELECT table, zookeeper_path FROM system.replicas WHERE database='db1' AND table IN ('events','.inner_id.table-id')"
    active_sql="SELECT count() FROM system.zookeeper WHERE path='/tables/events/replicas/ch-shard-0-1' AND name='is_active'"
    drop_sql="SYSTEM DROP REPLICA 'ch-shard-0-1' FROM TABLE \`db1\`.\`events\`"
    db_count=1
    table_count=0
    mv_count=1
    db_rc=0
    db_after=1
    create_rc=0
    table_after=1
    attempts=0
    replica_rows=$'events\t/tables/events'
    active_count=0
    drop_rc=0
    retry_rc=0
    retry_after=1
  }
  BeforeEach setup

  ch_query() {
    printf '%s %s\n' "$1" "$2" >> "$calls"
    [[ "$2" != "$fail_sql" ]] || return 1
    case "$1 $2" in
      "$target show databases"|"$peer show databases") echo default ;;
      "$peer $list_db") printf 'default\n\ndb1\n' ;;
      "$peer $list_tables") printf 'db1\tevents\ttable-id\n\ndb1\t.inner_id.mv-id\tinner-id\ndb1\tmv\tmv-id\n' ;;
      "$peer $show_db") printf '%s\n' "$db_ddl" ;;
      "$peer $show_table") printf '%s\n' "$table_ddl" ;;
      "$peer SHOW CREATE TABLE \`db1\`.\`mv\` FORMAT TabSeparatedRaw") echo 'CREATE MATERIALIZED VIEW db1.mv AS SELECT * FROM db1.events' ;;
      "$peer $inner_sql") echo inner-id ;;
      "$target SELECT count() FROM system.databases WHERE name='default'") echo 1 ;;
      "$target $check_db") echo "$db_count" ;;
      "$target $check_table")
        [[ "$table_count" != error ]] || return 1
        echo "$table_count" ;;
      "$target SELECT count() FROM system.tables WHERE database='db1' AND name='mv'") echo "$mv_count" ;;
      "$target $db_ddl;") db_count=$db_after; return "$db_rc" ;;
      "$target $create_table"|"$target $create_mv")
        attempts=$((attempts + 1))
        if [[ $attempts -gt 1 && $create_rc -eq 253 ]]; then
          table_after=$retry_after
          create_rc=$retry_rc
        fi
        if [[ "$2" == "$create_mv" ]]; then
          mv_count=$table_after
        else
          table_count=$table_after
        fi
        return "$create_rc"
        ;;
      "$peer $locate"|"$peer SELECT table, zookeeper_path FROM system.replicas WHERE database='db1' AND table IN ('mv','.inner_id.mv-id')")
        printf '%s\n' "$replica_rows" ;;
      "$peer $active_sql") echo "$active_count" ;;
      "$peer $drop_sql"|"$peer SYSTEM DROP REPLICA 'ch-shard-0-1' FROM TABLE \`db1\`.\`.inner_id.mv-id\`") return "$drop_rc" ;;
      *) return 1 ;;
    esac
  }

  It 'creates the database, expands {uuid} and preserves both materialized view UUIDs'
    db_count=0
    mv_count=0
    When call member_join
    The status should be success
    The contents of file "$calls" should include "$target CREATE DATABASE db1;"
    The contents of file "$calls" should include "$target $create_table"
    The contents of file "$calls" should include "$target $create_mv"
    The contents of file "$calls" should not include "SHOW CREATE TABLE \`db1\`.\`.inner"
  End

  It 'keeps a statement separator inside the database name'
    db_count=0
    check_db="SELECT count() FROM system.databases WHERE name='x; DROP DATABASE y'"
    show_db="SHOW CREATE DATABASE \`x; DROP DATABASE y\` FORMAT TabSeparatedRaw"
    db_ddl="CREATE DATABASE \`x; DROP DATABASE y\`"
    When call ensure_database "$peer" 'x; DROP DATABASE y'
    The status should be success
    The contents of file "$calls" should equal "$target $check_db
$peer $show_db
$target $db_ddl;
$target $check_db"
  End

  Context 'names containing spaces, quotes, semicolons and backslashes'
    quoted_names() {
      db_name="my db;\`'\\end"
      table_name="order details;\`'\\end"
      db_ident="\`my db;\\\`'\\\\end\`"
      table_ident="\`order details;\\\`'\\\\end\`"
      db_literal="'my db;\`\\'\\\\end'"
      table_literal="'order details;\`\\'\\\\end'"
      show_table="SHOW CREATE TABLE $db_ident.$table_ident FORMAT TabSeparatedRaw"
    }
    BeforeEach quoted_names

    It 'quotes the database as a literal for both checks and an identifier for SHOW CREATE'
      db_count=0
      check_db="SELECT count() FROM system.databases WHERE name=$db_literal"
      show_db="SHOW CREATE DATABASE $db_ident FORMAT TabSeparatedRaw"
      db_ddl="CREATE DATABASE $db_ident"
      When call ensure_database "$peer" "$db_name"
      The status should be success
      The contents of file "$calls" should equal "$target $check_db
$peer $show_db
$target $db_ddl;
$target $check_db"
    End

    It 'quotes database and table separately for checks and SHOW CREATE'
      check_table="SELECT count() FROM system.tables WHERE database=$db_literal AND name=$table_literal"
      table_ddl="CREATE TABLE $db_ident.$table_ident (id UInt64) ENGINE=Memory"
      create_table="$table_ddl;"
      When call ensure_table "$peer" "$db_name" "$table_name" table-id
      The status should be success
      The contents of file "$calls" should equal "$target $check_table
$peer $show_table
$target $create_table
$target $check_table"
    End

    It 'escapes the full inner table name when looking up its UUID'
      table_ddl="CREATE MATERIALIZED VIEW $db_ident.$table_ident AS SELECT 1"
      inner_sql="SELECT uuid FROM system.tables WHERE database = $db_literal AND name = '.inner_id.mv\\'\\\\id'"
      When call build_table_query "$peer" "$db_name" "$table_name" "mv'\\id"
      The status should be success
      The output should include 'CREATE MATERIALIZED VIEW'
      The contents of file "$calls" should equal "$peer $show_table
$peer $inner_sql"
    End

    It 'escapes the replica lookup, full Keeper path, replica name and DROP identifiers'
      KB_JOIN_MEMBER_POD_NAME="pod'\\one"
      replica_rows="$table_name"$'\t''/tables/a\b'
      locate="SELECT table, zookeeper_path FROM system.replicas WHERE database=$db_literal AND table IN ($table_literal,'.inner_id.t\\'\\\\id')"
      active_sql="SELECT count() FROM system.zookeeper WHERE path='/tables/a\\\\b/replicas/pod\\'\\\\one' AND name='is_active'"
      drop_sql="SYSTEM DROP REPLICA 'pod\\'\\\\one' FROM TABLE $db_ident.$table_ident"
      When call drop_stale_replica "$peer" "$db_name" "$table_name" "t'\\id"
      The status should be success
      The contents of file "$calls" should equal "$peer $locate
$peer $active_sql
$peer $drop_sql"
    End
  End

  It 'replays a complete schema without CREATE or DROP'
    table_count=1
    When call member_join
    The status should be success
    The contents of file "$calls" should not include 'CREATE'
    The contents of file "$calls" should not include 'DROP'
  End

  It 'creates only the missing view on a partial replay'
    table_count=1
    mv_count=0
    When call member_join
    The status should be success
    The contents of file "$calls" should include "$target $create_mv"
    The contents of file "$calls" should not include 'CREATE DATABASE'
    The contents of file "$calls" should not include 'CREATE TABLE db1.events'
  End

  Context 'when CREATE returns 253'
    conflict() {
      create_rc=253
      table_after=0
    }
    BeforeEach conflict

    It 'rechecks locally before locating, checking and dropping an inactive replica, then verifies the retry'
      When call ensure_table "$peer" db1 events table-id
      The status should be success
      The contents of file "$calls" should equal "$target $check_table
$peer $show_table
$target $create_table
$target $check_table
$peer $locate
$peer $active_sql
$peer $drop_sql
$target $create_table
$target $check_table"
    End

    It 'accepts a concurrent CREATE without cleaning up or retrying'
      table_after=1
      When call member_join
      The status should be success
      The variable attempts should equal 1
      The contents of file "$calls" should not include 'system.replicas'
      The contents of file "$calls" should not include 'DROP'
    End

    Context 'unsafe or indeterminate cleanup'
      Parameters
        active_count 1
        active_count unknown
        failure active_sql
        failure locate
        replica_rows ''
        replica_rows $'events\t/tables/events\nevents\t/other'
        replica_rows $'events\trelative'
        replica_rows $'events\t/bad\'path'
        table_after unknown
        table_after error
      End
      It 'fails without DROP or retry'
        if [[ "$1" == failure ]]; then
          fail_sql=${!2}
        else
          printf -v "$1" '%s' "$2"
        fi
        When call member_join
        The status should equal 1
        The stderr should include 'ERROR:'
        The variable attempts should equal 1
        The contents of file "$calls" should not include 'DROP'
        if [[ "$1" == replica_rows ]]; then
          The contents of file "$calls" should not include 'system.zookeeper'
        elif [[ "$1" == table_after ]]; then
          The contents of file "$calls" should not include 'system.replicas'
        fi
      End
    End

    It 'quotes the actual replicated inner table when repairing a materialized view'
      table_count=1
      mv_count=0
      replica_rows=$'.inner_id.mv-id\t/tables/events'
      When call member_join
      The status should be success
      The contents of file "$calls" should include "$peer SYSTEM DROP REPLICA 'ch-shard-0-1' FROM TABLE \`db1\`.\`.inner_id.mv-id\`"
      The variable attempts should equal 2
    End

    Context 'cleanup or retry failure'
      Parameters
        drop_rc 1 1
        retry_rc 57 2
        retry_after 0 2
      End
      It 'stops on failed DROP, failed CREATE retry or absent table after retry'
        printf -v "$1" '%s' "$2"
        When call member_join
        The status should equal 1
        The stderr should include 'ERROR:'
        The variable attempts should equal "$3"
        The contents of file "$calls" should include "$peer $drop_sql"
      End
    End
  End

  It 'skips self, empty and unhealthy entries and returns only the first healthy FQDN, including ordinal 10'
    CLICKHOUSE_POD_FQDN_LIST="$target:9000,,ch-shard-0-1.other,bad,$peer:9000,unused"
    When call pick_donor
    The status should be success
    The output should equal "$peer"
    The contents of file "$calls" should equal "bad show databases
$peer show databases"
  End

  Context 'missing or unavailable donors'
    Parameters
      empty ''
      commas ',,,'
      unhealthy 'bad,another-bad'
    End
    It 'fails on empty input or unhealthy peers'
      CLICKHOUSE_POD_FQDN_LIST=$2
      When call member_join
      The status should equal 1
      The stderr should include 'ERROR:'
      The contents of file "$calls" should not include 'CREATE'
    End
  End

  It 'succeeds without synchronization when only self is listed'
    CLICKHOUSE_POD_FQDN_LIST=",$target:9000,"
    When call member_join
    The status should be success
    The output should equal 'INFO: no peer to sync from'
    The contents of file "$calls" should equal "$target show databases"
  End

  Context 'concurrent creation or lost response'
    Parameters
      57
      1
    End
    It 'accepts an error only after confirming the object exists'
      db_count=0
      db_rc=82
      create_rc=$1
      When call member_join
      The status should be success
      The contents of file "$calls" should include "$target $create_table"
      The contents of file "$calls" should not include 'DROP'
    End
  End

  Context 'unconfirmed CREATE'
    Parameters
      57 0
      1 0
      0 0
      0 2
      0 unknown
      0 error
      0 ''
      0 $'1\n0'
    End
    It 'rejects missing or invalid post-CREATE counts'
      create_rc=$1
      table_after=$2
      When call member_join
      The status should equal 1
      The stderr should include 'ERROR:'
      The contents of file "$calls" should not include 'DROP'
    End
  End

  It 'never attempts replica cleanup for database error 253'
    db_count=0
    db_rc=253
    db_after=0
    When call member_join
    The status should equal 1
    The stderr should include 'ERROR:'
    The contents of file "$calls" should not include 'system.replicas'
    The contents of file "$calls" should not include 'DROP'
  End

  Context 'query failures'
    Parameters
      list_db
      list_tables
      show_db
      show_table
      inner_sql
      check_db
      check_table
    End
    It 'propagates discovery, existence check and DDL read errors without switching donors'
      db_count=0
      mv_count=0
      fail_sql=${!1}
      CLICKHOUSE_POD_FQDN_LIST="$peer,unused"
      When call member_join
      The status should equal 1
      The stderr should include 'ERROR:'
      The contents of file "$calls" should include "$fail_sql"
      The contents of file "$calls" should not include 'unused'
      if [[ "$1" == check_db ]]; then
        The contents of file "$calls" should not include 'CREATE DATABASE'
      elif [[ "$1" == check_table ]]; then
        The contents of file "$calls" should not include 'CREATE TABLE'
      fi
      The contents of file "$calls" should not include 'DROP'
    End
  End

  It 'stops before selecting a donor if the joining member is unhealthy'
    fail_sql='show databases'
    When call member_join
    The status should equal 1
    The stderr should include 'ERROR:'
    The contents of file "$calls" should equal "$target show databases"
  End
End
