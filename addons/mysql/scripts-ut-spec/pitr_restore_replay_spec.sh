# shellcheck shell=bash

Describe "MySQL PITR binlog replay"
  setup_replay() {
    fixture=$(mktemp -d)
    export fixture
    cat > "$fixture/wal-g" <<'SH'
#!/bin/sh
export WALG_MYSQL_BINLOG_END_TS='2026-12-07 12:00:00'
export WALG_MYSQL_CURRENT_BINLOG="$fixture/mysql binlog[1]"
/bin/sh -c "$WALG_MYSQL_BINLOG_REPLAY_COMMAND"
SH
    cat > "$fixture/mysqlbinlog" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$fixture/decode-args"
printf '%s\n' 'SELECT 1;'
exit "$decode_rc"
SH
    cat > "$fixture/mysql" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$fixture/replay-args"
cat > "$fixture/applied"
exit "$replay_rc"
SH
    chmod +x "$fixture/wal-g" "$fixture/mysqlbinlog" "$fixture/mysql"
  }

  BeforeEach 'setup_replay'
  AfterEach 'rm -rf "$fixture"'

  restore() (
    export PATH="$fixture:$PATH" PITR_DIR="$fixture/pitr"
    export MYSQL_ADMIN_USER='restore user' DP_DB_HOST='mysql host'
    export decode_rc="$1" replay_rc="$2"
    bash "${@:3}" -c 'source "$1/common-scripts.sh"; source "$1/mysql-pitr-restore.sh"' \
      _ "$SHELLSPEC_CWD/addons/mysql/dataprotection"
  )

  It "fails under ActionSet errexit when the decoder produces partial SQL and mysql succeeds"
    When call restore 17 0 -e
    The status should equal 17
    The stderr should include "mysqlbinlog decode failed (17)"
    The stdout should not include "mysql binlog replay done."
    The contents of file "$fixture/applied" should equal 'SELECT 1;'
  End

  It "propagates a mysql replay failure without outer errexit"
    When call restore 0 23
    The status should equal 23
    The stderr should include "mysql replay failed (23)"
    The stdout should not include "mysql binlog replay done."
  End

  It "reports both failed stages and returns the mysql failure"
    When call restore 141 23 -e
    The status should equal 23
    The stderr should include "mysqlbinlog decode failed (141)"
    The stderr should include "mysql replay failed (23)"
    The stdout should not include "mysql binlog replay done."
  End

  It "streams decoded SQL and reports completion on success"
    When call restore 0 0 -e
    The status should be success
    The stdout should include "mysql binlog replay done."
    The stderr should be blank
    The contents of file "$fixture/applied" should equal 'SELECT 1;'
    The contents of file "$fixture/decode-args" should equal "--stop-datetime=2026-12-07 12:00:00
$fixture/mysql binlog[1]"
    The contents of file "$fixture/replay-args" should equal "-u
restore user
-h
mysql host"
  End
End
