# shellcheck shell=bash

Describe 'ClickHouse member join SQL quoting'
  sed -n '/^function server_is_ok/,/^if server_is_ok/{ /^if server_is_ok/d; p; }' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/quoting-functions.sh"
  Include "$SHELLSPEC_TMPBASE/quoting-functions.sh"

  It 'escapes backticks and backslashes in identifiers'
    When call ch_ident "my db;\`'\\end"
    The output should equal "\`my db;\\\`'\\\\end\`"
  End

  It 'escapes single quotes and backslashes in literals'
    When call ch_literal "my db;\`'\\end"
    The output should equal "'my db;\`\\'\\\\end'"
  End

  Context 'queries sent to the donor'
    setup() {
      export KB_JOIN_MEMBER_POD_FQDN=target
      export KB_JOIN_MEMBER_POD_NAME="pod'\\one"
      ddl='CREATE TABLE example (id UInt64) ENGINE=Memory'
      create_rc=0
      calls="$SHELLSPEC_TMPBASE/quoting.calls"
      : > "$calls"
    }
    BeforeEach setup

    ch_query() {
      printf '%s %s\n' "$1" "$2" >> "$calls"
      case "$2" in
        'select name from system.databases '*) echo 'x; DROP DATABASE y' ;;
        'SHOW CREATE DATABASE '*) echo "CREATE DATABASE \`x; DROP DATABASE y\`" ;;
        'SELECT database,name, uuid '*) printf '%s\t%s\t%s\n' "db'1" 'ev;`ents' "mv'id" ;;
        'SHOW CREATE TABLE '*) echo "$ddl" ;;
        'SELECT uuid '*) echo inner-id ;;
        'CREATE TABLE '*)
          local rc=$create_rc
          create_rc=0
          return "$rc" ;;
      esac
    }

    capture_query() {
      "$1" donor >/dev/null || return
      grep -F " $2 " "$calls"
    }

    It 'keeps the statement separator inside the database identifier'
      When call capture_query create_databases 'SHOW CREATE DATABASE'
      The output should equal "donor SHOW CREATE DATABASE \`x; DROP DATABASE y\` FORMAT TabSeparatedRaw"
    End

    It 'quotes database and table identifiers separately'
      When call capture_query create_tables 'SHOW CREATE TABLE'
      The output should equal "donor SHOW CREATE TABLE \`db'1\`.\`ev;\\\`ents\` FORMAT TabSeparatedRaw"
    End

    It 'quotes the database and full inner table name as literals'
      ddl='CREATE MATERIALIZED VIEW example AS SELECT 1'
      When call capture_query create_tables 'SELECT uuid'
      The output should equal "donor SELECT uuid FROM system.tables WHERE database = 'db\\'1' AND name = '.inner_id.mv\\'id'"
    End

    It 'quotes the replica literal and both identifiers on error 253'
      create_rc=253
      When call capture_query create_tables 'SYSTEM DROP REPLICA'
      The output should equal "donor SYSTEM DROP REPLICA 'pod\\'\\\\one' FROM TABLE \`db'1\`.\`ev;\\\`ents\`"
    End
  End
End
