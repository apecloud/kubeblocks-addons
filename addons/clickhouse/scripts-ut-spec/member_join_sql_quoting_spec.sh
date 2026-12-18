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
        'donor SHOW CREATE '*) printf '%s\n' "$ddl" ;;
        'donor SELECT uuid '*) echo inner-id ;;
        'target CREATE '*)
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

    It 'quotes the database and full inner table name in the UUID lookup'
      ddl='CREATE MATERIALIZED VIEW example AS SELECT 1'
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$check_table
$show_table
donor SELECT uuid FROM system.tables WHERE database = 'db\\'\`\\\\test' AND name = '.inner_id.mv\\'\`\\\\id'
target $ddl;
$check_table"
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
