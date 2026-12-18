# shellcheck shell=bash

Describe 'ClickHouse member_join donor selection'
  join_script=$(mktemp "$SHELLSPEC_TMPBASE/member_join_donor.XXXXXX")
  sed -n '/^function member_join()/,/^# main$/p' ../scripts/member-join.sh > "$join_script"
  Include "$join_script"

  KB_JOIN_MEMBER_POD_NAME=pod-1
  KB_JOIN_MEMBER_POD_FQDN=pod-1.svc
  CLICKHOUSE_POD_FQDN_LIST=pod-2.svc,pod-3.svc
  calls=""

  server_is_ok() {
    calls+="check:$1 "
    [[ "$1" != down* && "$1" != "${unhealthy:-}" ]]
  }

  create_databases() {
    calls+="db:$1 "
    return "${db_status:-0}"
  }

  create_tables() {
    calls+="tables:$1 "
    return "${table_status:-0}"
  }

  join_quietly() {
    member_join >/dev/null
  }

  It 'skips self and unhealthy peers, then uses the first healthy peer even with a similar name'
    CLICKHOUSE_POD_FQDN_LIST=pod-1.other.svc:9000,down.svc:9000,pod-10.svc:9000,pod-3.svc
    When call join_quietly
    The status should be success
    The variable calls should equal 'check:pod-1.svc check:down.svc check:pod-10.svc db:pod-10.svc tables:pod-10.svc '
  End

  It 'fails when all peers are unhealthy'
    CLICKHOUSE_POD_FQDN_LIST=pod-1.svc,down1.svc,down2.svc
    When call join_quietly
    The status should equal 1
    The variable calls should equal 'check:pod-1.svc check:down1.svc check:down2.svc '
  End

  It 'succeeds without syncing when only self is listed'
    KB_JOIN_MEMBER_POD_FQDN=alias.svc
    CLICKHOUSE_POD_FQDN_LIST=alias.svc:9000
    When call join_quietly
    The status should be success
    The variable calls should equal 'check:alias.svc '
  End

  It 'fails on an empty list'
    CLICKHOUSE_POD_FQDN_LIST=""
    When call join_quietly
    The status should equal 1
    The variable calls should equal 'check:pod-1.svc '
  End

  It 'stops on database failure and returns its status'
    db_status=42
    When call join_quietly
    The status should equal 42
    The variable calls should equal 'check:pod-1.svc check:pod-2.svc db:pod-2.svc '
  End

  It 'stops on table failure and returns its status'
    table_status=43
    When call join_quietly
    The status should equal 43
    The variable calls should equal 'check:pod-1.svc check:pod-2.svc db:pod-2.svc tables:pod-2.svc '
  End

  It 'fails before checking peers when the joining server is unhealthy'
    unhealthy=pod-1.svc
    When call join_quietly
    The status should equal 1
    The variable calls should equal 'check:pod-1.svc '
  End
End

Describe 'member-join.sh entry guard'
  setup() {
    export KB_JOIN_MEMBER_POD_NAME=pod-1
    export KB_JOIN_MEMBER_POD_FQDN=pod-1.svc
    export CLICKHOUSE_POD_FQDN_LIST=pod-2.svc
    export query_log="$SHELLSPEC_TMPBASE/member-join-queries.log"
    stub="$SHELLSPEC_TMPBASE/member-join-common.sh"
    copy="$SHELLSPEC_TMPBASE/member-join.sh"
    : > "$query_log"
    cat > "$stub" <<'EOF'
ch_query() {
  echo "$*" >> "$query_log"
  return 1
}
EOF
    sed "s|^source /scripts/common\.sh$|source '$stub'|" ../scripts/member-join.sh > "$copy"
  }
  BeforeEach setup

  source_scripts() {
    local legacy="$SHELLSPEC_TMPBASE/member-join-legacy.sh"
    bash -c '. "$1"' bash "$copy" 2>/dev/null || return 1
    sed -n '/^function server_is_ok()/,/^if server_is_ok/p' "$copy" | sed '$d' > "$legacy"
    [[ -s "$legacy" ]] || return 1
    bash -c '. "$1" && . "$2"' bash "$stub" "$legacy"
  }

  run_script() {
    bash "$copy" 2>/dev/null
  }

  It 'does not run when sourcing the script or the legacy function extract'
    When call source_scripts
    The status should be success
    The contents of file "$query_log" should equal ''
  End

  It 'checks the joining server and propagates failure when executed directly'
    When call run_script
    The status should equal 1
    The output should include 'is not OK'
    The contents of file "$query_log" should equal 'pod-1.svc show databases'
  End
End
