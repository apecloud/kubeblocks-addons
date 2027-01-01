# shellcheck shell=sh
#
# E1 contract: the mariadbd command line must start fail-closed with a
# PORTABLE read_only value. NO_LOCK_NO_ADMIN is a runtime-variable enum,
# not a valid command-line boolean — my_getopt does not recognize it and
# silently sets read_only=OFF on every shipped version (verified on
# mariadb 11.4 AND 11.8 via `mariadbd --read-only=NO_LOCK_NO_ADMIN
# --verbose --help` → "boolean value 'NO_LOCK_NO_ADMIN' wasn't recognized.
# Set to OFF."), turning fail-closed intent into a fail-open startup window.
# The SQL path (set_fail_closed_read_only) keeps the NO_LOCK_NO_ADMIN →
# ON → 1 tiering for the stronger runtime fence where the engine supports it.

Describe "replication-entrypoint read_only fail-closed startup contract"
  ENTRYPOINT="${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh"

  It "removes the restore sentinel before a later syncer rebuild"
    dir="$SHELLSPEC_TMPBASE/restored-replication"
    mkdir -p "$dir"
    touch "$dir/mysql"
    init_restored() {
      { echo 'chown() { :; }'; sed '/^MYSQL_CLIENT_DIR=/,$d' "$ENTRYPOINT"; } |
        DATA_MOUNT="$dir" bash
    }
    When run init_restored
    The status should be success
    The path "$dir/mysql" should not be exist
  End

  It "rejects a flat volume before init-syncer writes to it"
    dir="$SHELLSPEC_TMPBASE/flat-replication"
    mkdir -p "$dir/mysql"
    init_flat() {
      helm template mariadb "$SHELLSPEC_CWD/addons/mariadb" -s templates/cmpd-replication.yaml |
        awk '/^    initContainers:/ { init = 1 }
             init && /DATA_MOUNT is required}/ { script = 1 }
             script && /imagePullPolicy:/ { exit }
             script' | DATA_MOUNT="$dir" /bin/sh
    }
    When run init_flat
    The status should equal 1
    The stderr should include "Legacy flat data found"
    The path "$dir/data" should not be exist
    The path "$dir/runtime-overrides.d" should not be exist
    The path "$dir/runtime-overrides.cnf" should not be exist
    The path "$dir/.replication-pending" should not be exist
  End

  extract_mariadbd_launch() {
    # The bootstrap launch: from the `docker-entrypoint.sh mariadbd \`
    # line to the line ending the backslash-continued argv (bind-address).
    awk '
      /docker-entrypoint\.sh mariadbd \\/ { in_cmd = 1 }
      in_cmd { print }
      in_cmd && /--bind-address=/ { exit }
    ' "${ENTRYPOINT}"
  }

  It "starts mariadbd with the portable boolean --read-only=ON"
    When call extract_mariadbd_launch
    The status should be success
    The output should include "--read-only=ON"
  End

  It "does NOT pass the non-portable enum NO_LOCK_NO_ADMIN on the command line"
    When call extract_mariadbd_launch
    The status should be success
    The output should not include "--read-only=NO_LOCK_NO_ADMIN"
  End

  It "keeps the SQL fail-closed helper tiering NO_LOCK_NO_ADMIN -> ON -> 1"
    # Runtime fence via SQL retains the stronger value where supported,
    # then falls back to ON and 1 (both universally valid).
    When run sh -c "grep -A12 'set_fail_closed_read_only()' '${ENTRYPOINT}'"
    The status should be success
    The output should include "SET GLOBAL read_only = NO_LOCK_NO_ADMIN;"
    The output should include "SET GLOBAL read_only = ON;"
    The output should include "SET GLOBAL read_only = 1;"
  End

  It "keeps binlogs and temporary files outside the engine directory"
    When call extract_mariadbd_launch
    The output should include '--datadir=${DATA_DIR}'
    The output should include '--tmpdir=${DATA_MOUNT}/tmp'
    The output should include '--log-bin=${DATA_MOUNT}/binlog/'
  End

  It "restores kbagent access after chown, including the startup pending marker"
    When call sed -n '/^chown -R mysql:mysql /,/^POD_INDEX=/p' "$ENTRYPOINT"
    The output should include 'chmod 2775 "${DATA_MOUNT}"'
    The output should include 'chmod 0775 "${DATA_MOUNT}/log"'
    The output should include 'chmod 755 "${DATA_DIR}"'
    The output should include 'chmod 755 "${DATA_MOUNT}/binlog"'
    The output should include 'chmod 0664'
  End
End
