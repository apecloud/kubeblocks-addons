# shellcheck shell=bash

Describe 'ClickHouse memberJoin schema sync'
  sed -n '/^function server_is_ok()/,/^# main$/p' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/member-join-functions.sh"
  Include "$SHELLSPEC_TMPBASE/member-join-functions.sh"

  setup() {
    set -o pipefail
    export KB_JOIN_MEMBER_POD_FQDN=target
    export KB_JOIN_MEMBER_POD_NAME=ch-2
    calls="$SHELLSPEC_TMPBASE/member-join.calls"
    : > "$calls"
    list_dbs="donor:select name from system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA','information_schema')"
    list_tables="donor:SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc"
    check_db="target:SELECT count() FROM system.databases WHERE name='db1'"
    check_table="target:SELECT count() FROM system.tables WHERE database='db1' AND name='events'"
    check_mv="target:SELECT count() FROM system.tables WHERE database='db1' AND name='mv'"
    check_wv="target:SELECT count() FROM system.tables WHERE database='db1' AND name='wv'"
    check_archive="target:SELECT count() FROM system.tables WHERE database='db1' AND name='events archive'"
    check_space="target:SELECT count() FROM system.databases WHERE name='db1 '"
    show_db="donor:SHOW CREATE DATABASE \`db1\` FORMAT TabSeparatedRaw"
    show_table="donor:SHOW CREATE TABLE \`db1\`.\`events\` FORMAT TabSeparatedRaw"
    show_mv="donor:SHOW CREATE TABLE \`db1\`.\`mv\` FORMAT TabSeparatedRaw"
    show_wv="donor:SHOW CREATE TABLE \`db1\`.\`wv\` FORMAT TabSeparatedRaw"
    show_archive="donor:SHOW CREATE TABLE \`db1\`.\`events archive\` FORMAT TabSeparatedRaw"
    show_space="donor:SHOW CREATE DATABASE \`db1 \` FORMAT TabSeparatedRaw"
    show_mv_uuid="$show_mv SETTINGS show_table_uuid_in_table_create_query_if_not_nil = 1"
    show_wv_uuid="$show_wv SETTINGS show_table_uuid_in_table_create_query_if_not_nil = 1"
    create_db='target:CREATE DATABASE db1;'
    create_table="target:CREATE TABLE db1.events ENGINE = ReplicatedMergeTree('/table-id', '{replica}');"
    mv_ddl="CREATE MATERIALIZED VIEW db1.mv UUID 'mv-id' TO INNER UUID 'inner-id' AS SELECT * FROM db1.events"
    create_mv="target:$mv_ddl;"
    locate="donor:SELECT table, zookeeper_path FROM system.replicas WHERE database='db1' AND table IN ('events','.inner_id.table-id')"
    check_active="donor:SELECT count() FROM system.zookeeper WHERE path='/table-id/replicas/ch-2' AND name='is_active'"
    drop="donor:SYSTEM DROP REPLICA 'ch-2' FROM TABLE \`db1\`.\`events\`"
    db_sync=$(printf '%s\n' "$list_dbs" "$check_db" "$show_db" "$create_db" "$check_db")
    table_sync=$(printf '%s\n' "$list_tables" "$check_table" "$show_table" "$create_table" "$check_table")
    through_drop=$(printf '%s\n' "$table_sync" "$locate" "$check_active" "$drop")

    databases=db1
    tables=$'db1\tevents\ttable-id'
    mv_row=$'db1\tmv\tmv-id'
    db_exists=0 table_exists=0 mv_exists=0
    create_rc=0 retry_rc=0 after_create=1 after_retry=1 fail_query=''
    table_attempts=0
  }
  BeforeEach setup

  count_result() {
    [[ "$1" != error ]] || return 7
    echo "$1"
  }

  ch_query() {
    local call="$1:$2"
    echo "$call" >> "$calls"
    [[ "$call" != "$fail_query" ]] || return 7
    case "$call" in
      "$list_dbs") echo "$databases" ;;
      "$list_tables") echo "$tables" ;;
      "$check_db") count_result "$db_exists" ;;
      "$check_table") count_result "$table_exists" ;;
      "$check_mv") count_result "$mv_exists" ;;
      "$check_wv") echo 0 ;;
      "$show_db") echo 'CREATE DATABASE db1' ;;
      "$show_table") echo "CREATE TABLE db1.events ENGINE = ReplicatedMergeTree('/{uuid}', '{replica}')" ;;
      "$show_mv") echo 'CREATE MATERIALIZED VIEW db1.mv AS SELECT * FROM db1.events' ;;
      "$show_mv_uuid") echo "$mv_ddl" ;;
      "$show_wv") echo 'CREATE WINDOW VIEW db1.wv AS SELECT * FROM db1.events' ;;
      "$create_db") db_exists=$after_create; return "$create_rc" ;;
      "$create_mv") mv_exists=1 ;;
      "$create_table")
        table_attempts=$((table_attempts + 1))
        if [[ $table_attempts == 1 ]]; then
          table_exists=$after_create
          return "$create_rc"
        fi
        table_exists=$after_retry
        return "$retry_rc" ;;
      "$locate") echo $'events\t/table-id' ;;
      "$check_active") echo 0 ;;
      "$drop") return 0 ;;
      "$check_space"|"$check_archive") echo 0 ;;
      "$show_space"|"$show_archive") return 62 ;;
      *) return 99 ;;
    esac
  }

  sync_schema() {
    create_databases donor && create_tables donor
  }

  It 'creates and verifies the schema, preserves UUIDs and skips both kinds of inner tables'
    tables+=$'\ndb1\t.inner_id.mv-id\tinner-id\ndb1\t.inner.mv\told-id\n'"$mv_row"
    When call sync_schema
    The status should equal 0
    The output should include 'Skip inner table: .inner_id.mv-id'
    The output should include 'Skip inner table: .inner.mv'
    The contents of file "$calls" should equal "$(printf '%s\n' "$db_sync" "$table_sync" "$check_mv" "$show_mv" "$show_mv_uuid" "$create_mv" "$check_mv")"
  End

  It 'only reads the lists and checks existence on a full replay'
    db_exists=1 table_exists=1 mv_exists=1
    tables+=$'\n'"$mv_row"
    When call sync_schema
    The status should equal 0
    The output should include 'Creating tables...'
    The contents of file "$calls" should equal "$(printf '%s\n' "$list_dbs" "$check_db" "$list_tables" "$check_table" "$check_mv")"
  End

  It 'creates only the missing table on a partial replay'
    db_exists=1 mv_exists=1
    tables+=$'\n'"$mv_row"
    When call sync_schema
    The status should equal 0
    The output should include 'Creating tables...'
    The contents of file "$calls" should equal "$(printf '%s\n' "$list_dbs" "$check_db" "$table_sync" "$check_mv")"
  End

  Context 'discovery and initial checks'
    Parameters
      create_databases list_dbs
      create_databases check_db
      create_databases show_db
      create_tables list_tables
      create_tables check_table
      create_tables show_table
      create_tables show_mv_uuid
      create_tables show_wv_uuid
    End
    It "stops at the failed $2 query"
      databases+=$'\nlater'
      fail_query=${!2}
      case "$fail_query" in
        "$show_mv_uuid") tables=$mv_row ;;
        "$show_wv_uuid") tables=$'db1\twv\twv-id' ;;
      esac
      tables+=$'\ndb1\tlater\tlater-id'
      When call "$1" donor
      The status should equal 1
      The output should include 'Creating'
      The contents of file "$calls" should end with "$fail_query"
      The contents of file "$calls" should not include 'later'
    End
  End

  Context 'CREATE and verification'
    # CREATE status, count after CREATE, expected function status
    Parameters
      0 0 1
      57 0 1
      57 1 0
      210 1 0
      0 error 1
      0 invalid 1
      0 2 1
      0 '' 1
      0 $'1\n0' 1
    End
    It "checks database existence after CREATE returns $1 and count returns '$2'"
      create_rc=$1 after_create=$2
      message='Creating databases...'
      [[ "$3" == 0 ]] || message='Database db1 create failed'
      When call create_databases donor
      The status should equal "$3"
      The output should include "$message"
      The contents of file "$calls" should equal "$db_sync"
    End
    It "checks table existence after CREATE returns $1 and count returns '$2'"
      create_rc=$1 after_create=$2
      message='Creating tables...'
      [[ "$3" == 0 ]] || message='Table db1.events create failed'
      When call create_tables donor
      The status should equal "$3"
      The output should include "$message"
      The contents of file "$calls" should equal "$table_sync"
    End
  End

  Context 'table CREATE returns 253'
    # Local count, retry status, final count, expected function status and last step
    Parameters
      1 0 1 0 recheck
      error 0 1 1 recheck
      0 0 1 1 drop_failure
      0 57 1 1 retry_failure
      0 0 0 1 verify
      0 0 1 0 verify
    End
    It "handles $5 with local count $1, retry status $2 and final count $3"
      create_rc=253 after_create=$1 retry_rc=$2 after_retry=$3
      case "$5" in
        recheck) expected=$table_sync ;;
        drop_failure) fail_query=$drop; expected=$through_drop ;;
        retry_failure) expected=$(printf '%s\n' "$through_drop" "$create_table") ;;
        verify) expected=$(printf '%s\n' "$through_drop" "$create_table" "$check_table") ;;
      esac
      When call create_tables donor
      The status should equal "$4"
      The output should include 'Creating tables...'
      The contents of file "$calls" should equal "$expected"
    End
  End

  It 'does not mistake events for events archive'
    table_exists=1
    tables+=$'\ndb1\tevents archive\tarchive-id'
    When call create_tables donor
    The status should equal 1
    The output should include 'Creating tables...'
    The contents of file "$calls" should equal "$(printf '%s\n' "$list_tables" "$check_table" "$check_archive" "$show_archive")"
  End

  It 'preserves a trailing space in the database name'
    db_exists=1
    databases='db1 '
    When call create_databases donor
    The status should equal 1
    The output should include 'Creating databases...'
    The contents of file "$calls" should equal "$(printf '%s\n' "$list_dbs" "$check_space" "$show_space")"
  End
End
