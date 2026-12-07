# shellcheck shell=bash

Describe "MySQL PITR disk-pressure cleanup"
  setup_archive() {
    fixture=$(mktemp -d)
    prefix=mysql-0-bin
    mkdir "$fixture/binlogs"
    local n suffix
    for ((n = 1; n <= 9; n++)); do
      printf -v suffix '%06d' "$n"
      touch "$fixture/binlogs/$prefix.$suffix"
      printf '%s.%s\t128\n' "$prefix" "$suffix" >> "$fixture/primary"
      printf 'replica-bin.%s\t128\n' "$suffix" >> "$fixture/replica"
      printf '/binlog_005/%s.%s.zst\n' "$prefix" "$suffix" >> "$fixture/objects"
    done
    printf '  Relay_Master_Log_File: %s.000009\n' "$prefix" > "$fixture/status"
    : > "$fixture/events"
  }

  BeforeEach 'setup_archive'
  AfterEach 'rm -rf "$fixture"'

  run_archive() (
    export fixture prefix
    export DP_DB_HOST=primary DP_DB_USER=archive DP_DB_PASSWORD=test DP_DB_PORT=3306
    export DP_TARGET_POD_NAME=mysql-0 TARGET_POD_ROLE=primary MYSQL_ADMIN_PASSWORD=''
    export VOLUME_DATA_DIR="$fixture" DP_BACKUP_BASE_PATH=/this-backup
    export PURGE_BINLOG=on BINLOG_ARCHIVE_INTERVAL=10 FLUSH_BINLOG_AFTER_SIZE=4096
    export KB_ITS_MYSQL_1_HOSTNAME=replica

    mysql() {
      local host sql
      while (( $# )); do
        case "$1" in
          -h) shift; host=$1 ;;
          -h*) host=${1#-h} ;;
          --host=*) host=${1#--host=} ;;
          -e) shift; sql=$1 ;;
          --execute=*) sql=${1#--execute=} ;;
        esac
        shift
      done
      case "$sql" in
        "SHOW VARIABLES LIKE 'log_bin_basename';")
          printf 'log_bin_basename\t%s/binlogs/%s\n' "$fixture" "$prefix" ;;
        'show slave status\G'|'show replica status\G') return 0 ;;
        'SHOW REPLICA STATUS\G'|'SHOW SLAVE STATUS\G')
          cat "$fixture/status"
          [[ ! -f "$fixture/status-failure" ]] ;;
        'SHOW BINARY LOGS')
          if [[ $host == "$DP_DB_HOST" ]]; then
            cat "$fixture/primary"
            [[ ! -f "$fixture/inventory-failure" ]]
          else
            cat "$fixture/replica"
          fi ;;
        'PURGE BINARY LOGS TO '*)
          printf '%s %s\n' "$host" "$sql" >> "$fixture/events" ;;
        *) return 1 ;;
      esac
    }

    datasafed() {
      case "$1" in
        stat) echo 'TotalSize 0' ;;
        list)
          [[ $DATASAFED_BACKEND_BASE_PATH == "$DP_BACKUP_BASE_PATH" ]] || return 1
          case "$*" in
            'list -f --recursive / -o json') jq -Rn '[inputs | {path: .}]' < "$fixture/objects" ;;
            'list -f /binlog_005/ -o json')
              jq -Rn '[inputs | ltrimstr("/") | select(test("^binlog_005/[^/]+$")) | {path: .}]' < "$fixture/objects" ;;
            *) return 1 ;;
          esac
          if [[ -f "$fixture/malformed-json" ]]; then echo '{'; fi
          [[ ! -f "$fixture/list-failure" ]] ;;
        *) return 1 ;;
      esac
    }

    df() { printf 'Filesystem blocks used free use mount\nvolume 100 90 10 90%% /\n'; }
    stat() { echo 0; }
    wal-g() { :; }
    sleep() {
      [[ $1 == "$BINLOG_ARCHIVE_INTERVAL" ]] || return 1
      echo 'cycle complete' >> "$fixture/events"
      exit 0
    }
    export -f mysql datasafed df stat wal-g sleep

    # The ActionSet concatenates these scripts under bash -e.
    "$BASH" -ec 'source "$1/common-scripts.sh"; source "$1/mysql-pitr-backup.sh"' \
      _ "$SHELLSPEC_CWD/addons/mysql/dataprotection" > "$fixture/archive.log" 2>&1
    local status=$?
    if (( status != 0 )); then cat "$fixture/archive.log" >&2; fi
    cat "$fixture/events"
    return "$status"
  )

  It "stops at the first upload gap even when a newer binlog was uploaded"
    printf '/binlog_005/%s.zst\n' "$prefix.000001" "$prefix.000003" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal "primary PURGE BINARY LOGS TO '$prefix.000002'
cycle complete"
  End

  It "keeps the first log if only similar object names or a directory match"
    printf '/binlog_005/%s\n' "$prefix.000001.zst/other.zst" "other-$prefix.000001.zst" \
      "$prefix.0000010.zst" "$prefix.000002.zst" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "keeps the oldest log when its only copies are outside the replay directory or nested below it"
    printf '%s\n' "/other/$prefix.000001.zst" "/binlog_005/staging/$prefix.000001.zst" \
      "/binlog_005/$prefix.000002.zst" > "$fixture/objects"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "retains the newest five primary logs and leaves the replica's own logs alone"
    When call run_archive
    The status should be success
    The output should equal "primary PURGE BINARY LOGS TO '$prefix.000005'
cycle complete"
  End

  It "skips cleanup when datasafed returns objects but exits with an error"
    touch "$fixture/list-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when the archive listing contains invalid JSON"
    touch "$fixture/malformed-json"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when SHOW BINARY LOGS returns partial output and fails"
    touch "$fixture/inventory-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End

  It "skips cleanup when replica status returns a position but exits with an error"
    touch "$fixture/status-failure"
    When call run_archive
    The status should be success
    The output should equal 'cycle complete'
  End
End
