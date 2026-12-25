# shellcheck shell=bash

Describe "FalkorDB PITR retention"
  Include ../dataprotection/common-scripts.sh

  # the retention period starts at 1000
  now=2000
  setup() {
    DP_TTL_SECONDS=1000
    repo=$(mktemp -d)
  }
  Before 'setup'
  cleanup() { rm -rf "$repo"; }
  After 'cleanup'

  # an object storage with the entries of the root directory.
  datasafed() {
    case "$*" in
      "list /") ls -p "$repo" ;;
      "rm -r "*/) rm -r "${repo:?}/$3" ;;
      "rm "*) rm "${repo:?}/$2" ;;
    esac
  }
  directory() {
    mkdir -p "$repo/$1.dir/appendonlydir"
    touch "$repo/$1.dir/appendonlydir/appendonly.aof.1."{base.rdb,incr.aof} "$repo/$1.dir/users.acl"
  }
  archive() { touch "$repo/$1.tar.zst"; }
  purge() { DP_purge_expired_files "$now" 0 / 600; }
  remaining() { find "$repo" -type f | sed "s|^$repo/||" | sort; }

  It "keeps all files of the only backup, however old they are"
    directory 100.1
    When call purge
    The output should equal ""
    The result of function remaining should equal "100.1.dir/appendonlydir/appendonly.aof.1.base.rdb
100.1.dir/appendonlydir/appendonly.aof.1.incr.aof
100.1.dir/users.acl"
  End

  It "keeps the backup that covers the start of the retention period"
    archive 100.1
    directory 200.2
    archive 900.3
    archive 1500.4
    directory 1900.5
    When call purge
    The output should equal "100.1.tar.zst
200.2.dir/"
    The result of function remaining should equal "1500.4.tar.zst
1900.5.dir/appendonlydir/appendonly.aof.1.base.rdb
1900.5.dir/appendonlydir/appendonly.aof.1.incr.aof
1900.5.dir/users.acl
900.3.tar.zst"
  End

  It "deletes the backup when the next one starts with the retention period"
    archive 900.1
    archive 1000.2
    When call purge
    The output should equal "900.1.tar.zst"
    The result of function remaining should equal "1000.2.tar.zst"
  End

  It "orders the backups by time"
    archive 999.10
    archive 99.9
    When call purge
    The output should equal "99.9.tar.zst"
    The result of function remaining should equal "999.10.tar.zst"
  End

  It "ignores the files that are not backups"
    touch "$repo/100.json" "$repo/kubeblocks-backup.json"
    archive 900.1
    When call purge
    The output should equal ""
    The result of function remaining should equal "100.json
900.1.tar.zst
kubeblocks-backup.json"
  End

  It "deletes nothing without a retention period"
    DP_TTL_SECONDS=""
    archive 100.1
    archive 200.2
    When call purge
    The output should equal ""
    The result of function remaining should equal "100.1.tar.zst
200.2.tar.zst"
  End

  Describe "purge_expired_files()"
    eval "$(sed -n '/^function purge_expired_files()/,/^}/p' ../dataprotection/pitr-backup.sh)"
    date() { echo "$now"; }
    DP_save_backup_status_info() { :; }

    purge_twice() {
      global_last_purge_time=0
      archive 100.1
      archive 200.2
      purge_expired_files
      now=3000
      archive 1500.3
      purge_expired_files
    }

    It "cleans up again after the interval"
      When call purge_twice
      The output should include "Cleanup expired aof files: 100.1.tar.zst"
      The output should include "Cleanup expired aof files: 200.2.tar.zst"
      The result of function remaining should equal "1500.3.tar.zst"
    End
  End
End
