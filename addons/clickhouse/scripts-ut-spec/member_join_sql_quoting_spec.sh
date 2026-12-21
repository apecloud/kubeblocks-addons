# shellcheck shell=bash

Describe 'ClickHouse member join SQL quoting'
  sed -n '/^function server_is_ok()/,/^# main$/p' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/quoting-functions.sh"
  Include "$SHELLSPEC_TMPBASE/quoting-functions.sh"

  It 'escapes backticks and backslashes in identifiers'
    When call ch_ident "my db;\`'\\end"
    The output should equal "\`my db;\\\`'\\\\end\`"
  End

  It 'escapes single quotes and backslashes in literals'
    When call ch_literal "my db;\`'\\end"
    The output should equal "'my db;\`\\'\\\\end'"
  End

  It 'decodes TSV escapes once and preserves a trailing newline'
    field="\\'\`"'\\b\\n\t\r\b\f\n'
    When call ch_unescape_tsv field
    The status should be success
    The value "$field" should equal "'\`"'\b\n'$'\t\r\b\f\n'
  End

  It 'preserves unknown escapes and a trailing backslash'
    field="a\\x\\"
    When call ch_unescape_tsv field
    The status should be success
    The value "$field" should equal "a\\x\\"
  End

  It 'rejects a TSV NUL that Bash cannot store'
    field='a\0b'
    When call ch_unescape_tsv field
    The status should equal 1
    The value "$field" should equal 'a\0b'
  End

  Context 'queries sent to the donor and target'
    setup() {
      export KB_JOIN_MEMBER_POD_FQDN=target
      export KB_JOIN_MEMBER_POD_NAME="pod'\\two"
      calls="$SHELLSPEC_TMPBASE/quoting.calls"
      : > "$calls"
      # Default TabSeparated fields, unlike the raw SHOW CREATE result.
      db_tsv="db\\'\`\\\\test"
      table_tsv="ev;\`\\'\\\\ents"
      uuid_tsv="mv\\'\`\\\\id"
      replica_tsv=".inner_id.$uuid_tsv"
      path_tsv='/tables/a\\b'
      ddl='CREATE TABLE example (id UInt64) ENGINE=Memory'
      uuid_ddl=''
      exists=0
      create_rc=0
      active_count=0
      check_db=''
      check_table="target SELECT count() FROM system.tables WHERE database='db\\'\`\\\\test' AND name='ev;\`\\'\\\\ents'"
      show_table="donor SHOW CREATE TABLE \`db'\\\`\\\\test\`.\`ev;\\\`'\\\\ents\` FORMAT TabSeparatedRaw"
      locate="donor SELECT table, zookeeper_path FROM system.replicas WHERE database='db\\'\`\\\\test' AND table IN ('ev;\`\\'\\\\ents','.inner_id.mv\\'\`\\\\id')"
      check_active="donor SELECT count() FROM system.zookeeper WHERE path='/tables/a\\\\b/replicas/pod\\'\\\\two' AND name='is_active'"
      through_locate="$check_table
$show_table
target $ddl;
$check_table
$locate"
    }
    BeforeEach setup

    ch_query() {
      case "$1 $2" in
        'donor select name from system.databases '*) printf '%s\n' "$db_tsv"; return ;;
        'donor SELECT database,name, uuid '*) printf '%s\t%s\t%s\n' "$db_tsv" "$table_tsv" "$uuid_tsv"; return ;;
      esac
      printf '%s %s\n' "$1" "$2" >> "$calls"
      case "$1 $2" in
        "$check_table"|"$check_db") echo "$exists" ;;
        "$check_active") echo "$active_count" ;;
        'target SELECT count() '*|'donor SELECT count() FROM system.zookeeper '*) echo 0 ;;
        "$show_table SETTINGS show_table_uuid_in_table_create_query_if_not_nil = 1")
          [[ -n "$uuid_ddl" ]] || return 1
          printf '%s\n' "$uuid_ddl" ;;
        'donor SHOW CREATE '*' SETTINGS '*) return 1 ;;
        'donor SHOW CREATE '*) printf '%s\n' "$ddl" ;;
        'target CREATE '*|'target SET '*)
          if [[ "$create_rc" == 253 ]]; then
            create_rc=0
            return 253
          fi
          exists=1 ;;
        'donor SELECT table, zookeeper_path '*) printf '%s\t%s\n' "$replica_tsv" "$path_tsv" ;;
        'donor SYSTEM DROP REPLICA '*) return 0 ;;
        *) return 1 ;;
      esac
    }

    It 'quotes the database as a literal for both checks and as an identifier for SHOW CREATE'
      db_tsv="x\\'\`\\\\y; DROP DATABASE z"
      ddl="CREATE DATABASE \`x'\\\`\\\\y; DROP DATABASE z\`"
      check_db="target SELECT count() FROM system.databases WHERE name='x\\'\`\\\\y; DROP DATABASE z'"
      When call create_databases donor
      The status should be success
      The output should include 'Creating databases'
      The contents of file "$calls" should equal "$check_db
donor SHOW CREATE DATABASE \`x'\\\`\\\\y; DROP DATABASE z\` FORMAT TabSeparatedRaw
target $ddl;
$check_db"
    End

    It 'skips an existing single-quoted table on replay'
      db_tsv=db
      table_tsv="O\\'Brien"
      check_table="target SELECT count() FROM system.tables WHERE database='db' AND name='O\\'Brien'"
      exists=1
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$check_table"
    End

    It 'quotes database and table separately in checks and SHOW CREATE'
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$check_table
$show_table
target $ddl;
$check_table"
    End

    Context 'views with quoted names'
      setup_view() {
        db_tsv='my-db'
        table_tsv='v`\\data'
        uuid_tsv='11111111-1111-4111-8111-111111111111'
        view="\`my-db\`.\`v\\\`\\\\data\`"
        check_table="target SELECT count() FROM system.tables WHERE database='my-db' AND name='v\`\\\\data'"
        show_table="donor SHOW CREATE TABLE $view FORMAT TabSeparatedRaw"
        view_calls="$check_table
$show_table
$show_table SETTINGS show_table_uuid_in_table_create_query_if_not_nil = 1"
      }
      BeforeEach setup_view

      It 'preserves both UUIDs in the raw materialized view DDL'
        definition="ENGINE = MergeTree ORDER BY id
AS SELECT id FROM \`my-db\`.events"
        ddl="CREATE MATERIALIZED VIEW $view $definition"
        uuid_ddl="CREATE MATERIALIZED VIEW $view UUID '$uuid_tsv' TO INNER UUID '22222222-2222-4222-8222-222222222222' $definition"
        When call create_tables donor
        The status should be success
        The output should include 'Creating tables'
        The contents of file "$calls" should equal "$view_calls
target $uuid_ddl;
$check_table"
      End

      It 'keeps an explicit materialized view target without adding an inner UUID'
        definition="TO \`my-db\`.archive AS SELECT id FROM \`my-db\`.events"
        ddl="CREATE MATERIALIZED VIEW $view $definition"
        uuid_ddl="CREATE MATERIALIZED VIEW $view UUID '$uuid_tsv' $definition"
        When call create_tables donor
        The status should be success
        The output should include 'Creating tables'
        The contents of file "$calls" should equal "$view_calls
target $uuid_ddl;
$check_table"
      End

      It 'prepends the window view settings to the raw DDL with UUID'
        definition="ENGINE = Memory AS SELECT count() FROM \`my-db\`.events GROUP BY tumble(ts, INTERVAL 1 MINUTE)"
        ddl="CREATE WINDOW VIEW $view $definition"
        uuid_ddl="CREATE WINDOW VIEW $view UUID '$uuid_tsv' $definition"
        When call create_tables donor
        The status should be success
        The output should include 'Creating tables'
        The contents of file "$calls" should equal "$view_calls
target SET allow_experimental_window_view = 1;set allow_experimental_analyzer=0;$uuid_ddl;;
$check_table"
      End
    End

    It 'quotes both replica candidates, the full Keeper path and the actual replica on 253'
      create_rc=253
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$through_locate
$check_active
donor SYSTEM DROP REPLICA 'pod\\'\\\\two' FROM TABLE \`db'\\\`\\\\test\`.\`.inner_id.mv'\\\`\\\\id\`
target $ddl;
$check_table"
    End

    It 'refuses to drop an active replica with a backslash in its path'
      KB_JOIN_MEMBER_POD_NAME=ch-1
      db_tsv=db
      table_tsv=events
      uuid_tsv=table-id
      replica_tsv=events
      check_table="target SELECT count() FROM system.tables WHERE database='db' AND name='events'"
      check_active="donor SELECT count() FROM system.zookeeper WHERE path='/tables/a\\\\b/replicas/ch-1' AND name='is_active'"
      create_rc=253
      active_count=1
      When call create_tables donor
      The status should equal 1
      The output should include 'Cannot confirm replica ch-1 is inactive'
      The contents of file "$calls" should equal "$check_table
donor SHOW CREATE TABLE \`db\`.\`events\` FORMAT TabSeparatedRaw
target $ddl;
$check_table
donor SELECT table, zookeeper_path FROM system.replicas WHERE database='db' AND table IN ('events','.inner_id.table-id')
$check_active"
    End

    Parameters
      "/bad\\'path"
      '/bad\tpath'
      '/bad\n'
    End
    It 'rejects invalid TSV-escaped paths before checking Keeper'
      path_tsv=$1
      create_rc=253
      When call create_tables donor
      The status should equal 1
      The output should include 'Invalid replica path'
      The contents of file "$calls" should equal "$through_locate"
    End
  End
End
