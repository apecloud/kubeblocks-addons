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

  Context 'queries sent to the donor and target'
    setup() {
      export KB_JOIN_MEMBER_POD_FQDN=target
      export KB_JOIN_MEMBER_POD_NAME="pod'\\one"
      calls="$SHELLSPEC_TMPBASE/quoting.calls"
      : > "$calls"
      db_name="db'\`1"
      table_name="ev;\`'\\ents"
      table_id="mv'id"
      ddl='CREATE TABLE example (id UInt64) ENGINE=Memory'
      exists=0
      create_rc=0
      check_table="target SELECT count() FROM system.tables WHERE database='db\\'\`1' AND name='ev;\`\\'\\\\ents'"
      show_table="donor SHOW CREATE TABLE \`db'\\\`1\`.\`ev;\\\`'\\\\ents\` FORMAT TabSeparatedRaw"
    }
    BeforeEach setup

    ch_query() {
      case "$1 $2" in
        'donor select name from system.databases '*) printf '%s\n' "$db_name"; return ;;
        'donor SELECT database,name, uuid '*) printf '%s\t%s\t%s\n' "$db_name" "$table_name" "$table_id"; return ;;
      esac
      printf '%s %s\n' "$1" "$2" >> "$calls"
      case "$1 $2" in
        'target SELECT count() '*) echo "$exists" ;;
        'donor SHOW CREATE '*) printf '%s\n' "$ddl" ;;
        'donor SELECT uuid '*) echo inner-id ;;
        'target CREATE '*)
          if [[ "$create_rc" == 253 ]]; then
            create_rc=0
            return 253
          fi
          exists=1 ;;
        'donor SELECT table, zookeeper_path '*) printf '%s\t%s\n' ".inner_id.$table_id" '/tables/a\b' ;;
        'donor SELECT count() FROM system.zookeeper '*) echo 0 ;;
        'donor SYSTEM DROP REPLICA '*) return 0 ;;
        *) return 1 ;;
      esac
    }

    It 'quotes the database as a literal for both checks and as an identifier for SHOW CREATE'
      db_name="x'\\y; DROP DATABASE z"
      ddl="CREATE DATABASE \`x'\\\\y; DROP DATABASE z\`"
      check_db="target SELECT count() FROM system.databases WHERE name='x\\'\\\\y; DROP DATABASE z'"
      When call create_databases donor
      The status should be success
      The output should include 'Creating databases'
      The contents of file "$calls" should equal "$check_db
donor SHOW CREATE DATABASE \`x'\\\\y; DROP DATABASE z\` FORMAT TabSeparatedRaw
target $ddl;
$check_db"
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
      table_name='mv'
      check_mv="target SELECT count() FROM system.tables WHERE database='db\\'\`1' AND name='mv'"
      ddl='CREATE MATERIALIZED VIEW example AS SELECT 1'
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$check_mv
donor SHOW CREATE TABLE \`db'\\\`1\`.\`mv\` FORMAT TabSeparatedRaw
donor SELECT uuid FROM system.tables WHERE database = 'db\\'\`1' AND name = '.inner_id.mv\\'id'
target $ddl;
$check_mv"
    End

    It 'quotes both replica candidates, the full Keeper path and the actual replica on 253'
      create_rc=253
      table_id="mv'\`\\id"
      When call create_tables donor
      The status should be success
      The output should include 'Creating tables'
      The contents of file "$calls" should equal "$check_table
$show_table
target $ddl;
$check_table
donor SELECT table, zookeeper_path FROM system.replicas WHERE database='db\\'\`1' AND table IN ('ev;\`\\'\\\\ents','.inner_id.mv\\'\`\\\\id')
donor SELECT count() FROM system.zookeeper WHERE path='/tables/a\\\\b/replicas/pod\\'\\\\one' AND name='is_active'
donor SYSTEM DROP REPLICA 'pod\\'\\\\one' FROM TABLE \`db'\\\`1\`.\`.inner_id.mv'\\\`\\\\id\`
target $ddl;
$check_table"
    End
  End
End
