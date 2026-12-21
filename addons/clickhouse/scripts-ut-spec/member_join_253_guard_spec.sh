# shellcheck shell=bash

Describe 'ClickHouse create_tables when CREATE returns 253'
  sed -n '/^function server_is_ok()/,/^# main$/p' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/join-253.sh"
  Include "$SHELLSPEC_TMPBASE/join-253.sh"

  setup() {
    export KB_JOIN_MEMBER_POD_NAME=ch-1
    export KB_JOIN_MEMBER_POD_FQDN=target
    calls="$SHELLSPEC_TMPBASE/join-253.calls"
    : > "$calls"
    donor_table=$'db1\tevents\ttable-id'
    ddl='CREATE TABLE db1.events'
    check_table="SELECT count() FROM system.tables WHERE database='db1' AND name='events'"
    replica_rows=$'events\t/tables/events'
    active_count=0
    locate_rc=0 active_rc=0 drop_rc=0 retry_rc=0
    locate="SELECT table, zookeeper_path FROM system.replicas WHERE database='db1' AND table IN ('events','.inner_id.table-id')"
    check="SELECT count() FROM system.zookeeper WHERE path='/tables/events/replicas/ch-1' AND name='is_active'"
    drop="SYSTEM DROP REPLICA 'ch-1' FROM TABLE \`db1\`.\`events\`"
    through_locate="target $check_table
target $ddl;
target $check_table
donor $locate"
    through_check="$through_locate
donor $check"
    through_drop="$through_check
donor $drop"
  }
  BeforeEach setup

  ch_query() {
    case "$1 $2" in
      "donor SELECT database,name, uuid FROM system.tables "*) echo "$donor_table"; return ;;
      "donor SHOW CREATE TABLE \`db1\`.\`mv\` FORMAT TabSeparatedRaw SETTINGS show_table_uuid_in_table_create_query_if_not_nil = 1")
        echo "$mv_ddl"; return ;;
      "donor SHOW CREATE TABLE "*" SETTINGS "*) return 1 ;;
      "donor SHOW CREATE TABLE "*) echo "$ddl"; return ;;
    esac
    # Keep the target checks and cleanup sequence across query subshells.
    printf '%s %s\n' "$1" "$2" >> "$calls"
    case "$1 $2" in
      "target $check_table")
        if [[ $(grep -c '^target CREATE ' "$calls") -lt 2 ]]; then
          echo 0
        else
          echo 1
        fi ;;
      "target CREATE "*)
        [[ $(grep -c '^target CREATE ' "$calls") -gt 1 ]] || return 253
        return "$retry_rc" ;;
      "donor $locate") echo "$replica_rows"; return "$locate_rc" ;;
      "donor $check") echo "$active_count"; return "$active_rc" ;;
      "donor $drop") return "$drop_rc" ;;
      *) return 1 ;;
    esac
  }

  It 'drops an inactive replica and retries CREATE once'
    When call create_tables donor
    The status should be success
    The output should include "$ddl"
    The contents of file "$calls" should equal "$through_drop
target $ddl;
target $check_table"
  End

  It 'drops the actual inner table replica and retries the materialized view'
    donor_table=$'db1\tmv\tmv-id'
    ddl='CREATE MATERIALIZED VIEW db1.mv AS SELECT * FROM db1.events'
    check_table="SELECT count() FROM system.tables WHERE database='db1' AND name='mv'"
    mv_ddl="CREATE MATERIALIZED VIEW db1.mv UUID 'mv-id' TO INNER UUID 'inner-id' AS SELECT * FROM db1.events"
    replica_rows=$'.inner_id.mv-id\t/tables/mv'
    locate="SELECT table, zookeeper_path FROM system.replicas WHERE database='db1' AND table IN ('mv','.inner_id.mv-id')"
    check="SELECT count() FROM system.zookeeper WHERE path='/tables/mv/replicas/ch-1' AND name='is_active'"
    drop="SYSTEM DROP REPLICA 'ch-1' FROM TABLE \`db1\`.\`.inner_id.mv-id\`"
    When call create_tables donor
    The status should be success
    The output should include 'CREATE MATERIALIZED VIEW'
    The contents of file "$calls" should equal "target $check_table
target $mv_ddl;
target $check_table
donor $locate
donor $check
donor $drop
target $mv_ddl;
target $check_table"
  End

  Parameters
    locate_rc 1
    replica_rows ''
    replica_rows $'events\t/tables/events\nevents\t/other'
    replica_rows $'events\trelative'
    replica_rows $'events\t/bad\'path'
    replica_rows $'\t/tables/events'
    replica_rows $'events\t/tables/events\textra'
    replica_rows $'events\t\t/tables/events'
    active_rc 1
    active_count 1
    active_count unknown
    active_count ''
    drop_rc 1
    retry_rc 57
  End
  It "stops at the first failed or unsafe step ($1)"
    printf -v "$1" '%s' "$2"
    case "$1" in
      locate_rc|replica_rows) expected="$through_locate" ;;
      active_rc|active_count) expected="$through_check" ;;
      drop_rc) expected="$through_drop" ;;
      retry_rc) expected="$through_drop
target $ddl;" ;;
    esac
    When call create_tables donor
    The status should equal 1
    The output should include "$ddl"
    The contents of file "$calls" should equal "$expected"
  End
End
