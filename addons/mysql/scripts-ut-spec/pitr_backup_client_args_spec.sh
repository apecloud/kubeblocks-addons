# shellcheck shell=bash

Describe "MySQL PITR backup client arguments"
  run_backup() (
    MYSQL_ADMIN_PASSWORD=''
    DP_DB_USER='archive user'
    DP_DB_HOST='mysql pitr_*'
    DP_DB_PORT=3307
    VOLUME_DATA_DIR=/mock-data
    USE_REPLICA_STATUS=true
    TARGET_POD_ROLE=secondary
    FLUSH_BINLOG_AFTER_SIZE=100
    DP_ARCHIVE_INTERVAL=0s
    binlog_size=$1

    mysql() {
      # Keep argument boundaries visible outside the script's pipelines.
      printf '<%s>' "$@" >&3
      printf '\n' >&3
      case "$*" in
        *log_bin_basename*) printf 'log_bin_basename\t/mock-data/mysql-bin\n' ;;
        *'show replica status'*) echo 'Replica_IO_Running: Yes' ;;
      esac
    }
    DP_log() { :; }
    ls() { echo mysql-bin.000001; }
    stat() { echo "$binlog_size"; }
    mysqlbinlog() { echo 'Xid = 1'; }
    wal-g() { exit 0; } # Stop before uploading the first binlog.

    source "$SHELLSPEC_CWD/addons/mysql/dataprotection/mysql-pitr-backup.sh" 3>&1
  )

  Parameters
    101 size
    1 interval
  End
  It "preserves connection arguments for the probe, role check and $2 flush"
    connection='<--user=archive user><--host=mysql pitr_*><--port=3307>'
    When call run_backup "$1"
    The status should be success
    The lines of output should equal 3
    The line 1 of output should equal "$connection<--skip-column-names><--execute=SHOW VARIABLES LIKE 'log_bin_basename';>"
    The line 2 of output should equal "$connection<--execute=show replica status\G>"
    The line 3 of output should equal "$connection<--skip-column-names><--execute=flush binary logs>"
  End
End
