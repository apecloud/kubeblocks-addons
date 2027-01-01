# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "pitr_dataprotection_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

Describe "Redis PITR dataprotection scripts"
  setup_pitr_env() {
    PITR_SCRIPTS=$(cd ../dataprotection && pwd)
    PITR_TMP=$(mktemp -d)
    PITR_WORKDIR="$PITR_TMP/work"
    PITR_BIN="$PITR_TMP/bin"
    PITR_DATASAFED_LOG="$PITR_TMP/datasafed.log"
    PITR_RM_MARKER="$PITR_TMP/datasafed-rm.marker"

    mkdir -p "$PITR_WORKDIR" "$PITR_BIN" "$PITR_TMP/data/appendonlydir"
    export PATH="$PITR_BIN:$PATH"
    export DATA_DIR="$PITR_TMP/data"
    export DP_DATASAFED_BIN_PATH="$PITR_BIN"
    export DP_BACKUP_BASE_PATH="/"
    export DP_DB_HOST="127.0.0.1"
    export DP_DB_PORT="6379"
    export DP_DB_PASSWORD=""
    export REDIS_CLI_TLS_CMD=""
    export DP_BACKUP_INFO_FILE="$PITR_TMP/backup-info.json"
    export LOG_ARCHIVE_SECONDS="600"
    export DP_RESTORE_TIME="1970-01-01T00:20:00Z"
    export PITR_DATASAFED_LOG PITR_RM_MARKER

    cat >"$PITR_BIN/date" <<'EOF'
#!/bin/sh
if [ "$1" = "-d" ]; then
  case "$2" in
    invalid) exit 1 ;;
    *00:20:00*) echo 1200 ;;
    *) echo 2000 ;;
  esac
  exit 0
fi
if [ "$1" = "+%s" ]; then
  echo 2000
  exit 0
fi
if [ "$1" = "-u" ]; then
  echo "1970-01-01 00:00:00"
  exit 0
fi
echo 2000
EOF

    cat >"$PITR_BIN/redis-cli" <<'EOF'
#!/bin/sh
case "$*" in
  *"CONFIG GET appenddirname"*) printf 'appenddirname\nappendonlydir\n' ;;
  *"CONFIG GET appendfilename"*) printf 'appendfilename\nappendonly.aof\n' ;;
  *"CONFIG GET aof-use-rdb-preamble"*) printf 'aof-use-rdb-preamble\nyes\n' ;;
  *"CONFIG GET aof-timestamp-enabled"*) printf 'aof-timestamp-enabled\nyes\n' ;;
  *"CONFIG GET aof-disable-auto-gc"*) printf 'aof-disable-auto-gc\nyes\n' ;;
  *) echo "OK" ;;
esac
EOF

    cat >"$PITR_BIN/redis-check-rdb" <<'EOF'
#!/bin/sh
echo "ctime '1000'"
EOF

    cat >"$PITR_BIN/datasafed" <<'EOF'
#!/bin/sh
case "$1" in
  list)
    if [ "$3" = "--name" ]; then
      [ "$*" = "list -d --name 1000.1.dir /" ] || exit 2
      case "$PITR_DIR_MODE" in
        present) echo "1000.1.dir/" ;;
        partial) echo "1000.1.dir/"; exit 42 ;;
        unexpected) echo "1000.10.dir/" ;;
      esac
      exit 0
    fi
    case "$PITR_DATASAFED_LIST_MODE" in
      start-empty) exit 42 ;;
      start-partial) echo "1000.1.dir/"; exit 42 ;;
      status-empty|status-partial)
        if [ "$2" = "/" ]; then
          if [ "$PITR_DATASAFED_LIST_MODE" = "status-partial" ]; then echo "1000.1.tar.zst"; fi
          exit 42
        fi
        ;;
      directory-*)
        if [ "$2" = "-r" ]; then
          [ "$PITR_DATASAFED_LIST_MODE" = directory-empty ] && exit 0
          echo "1000.1.dir/appendonlydir/appendonly.aof.1.incr.aof"
          [ "$PITR_DATASAFED_LIST_MODE" = directory-partial ] && exit 42
          echo
          echo "1000.1.dir/appendonlydir/appendonly.aof.manifest"
        else
          echo "1000.1.dir/"
        fi ;;
      partial) echo "1000.1.tar.zst"; exit 42 ;;
      tar|valid-tar) echo "1000.1.tar.zst" ;;
      unknown) echo "1000.1.bad" ;;
      *) : ;;
    esac
    ;;
  push)
    echo "push $*" >> "$PITR_DATASAFED_LOG"
    if [ "$2" = "-z" ]; then cat >/dev/null; fi
    exit "${PITR_PUSH_STATUS:-0}"
    ;;
  pull)
    echo "pull $*" >> "$PITR_DATASAFED_LOG"
    case "$PITR_DATASAFED_LIST_MODE" in
      directory-*) echo "downloading $2" ;;
      valid-tar) tar -cf - users.acl ;;
      *) printf 'not-a-tar' ;;
    esac
    exit "${PITR_PULL_STATUS:-0}"
    ;;
  rm)
    echo "rm $*" >> "$PITR_DATASAFED_LOG"
    touch "$PITR_RM_MARKER"
    [ "$*" = "rm -r 1000.1.dir" ] && [ "$PITR_DIR_MODE" = "present" ] || exit 1
    exit "${PITR_RM_STATUS:-0}"
    ;;
  stat)
    echo "TotalSize ${PITR_TOTAL_SIZE:-0}"
    ;;
esac
EOF

    chmod +x "$PITR_BIN/date" "$PITR_BIN/redis-cli" "$PITR_BIN/redis-check-rdb" "$PITR_BIN/datasafed"
  }

  cleanup_pitr_env() {
    rm -rf "$PITR_TMP"
  }

  BeforeEach "setup_pitr_env"
  AfterEach "cleanup_pitr_env"

  run_pitr_backup() {
    (
      cd "$PITR_WORKDIR" || exit 1
      # Stop after one backup cycle, without waiting for the archive interval.
      sleep() { echo "next sequence: ${global_backup_seq:?}"; exit 0; }
      . "$PITR_SCRIPTS/common-scripts.sh"
      . "$PITR_SCRIPTS/pitr-backup.sh"
    )
  }

  run_pitr_restore() {
    (
      cd "$PITR_WORKDIR" || exit 1
      . "$PITR_SCRIPTS/common-scripts.sh"
      . "$PITR_SCRIPTS/pitr-restore.sh"
    )
  }

  prepare_archive_pair() {
    echo "file appendonly.aof.2.incr.aof seq 2 type i" > "$DATA_DIR/appendonlydir/appendonly.aof.manifest"
    echo "base" > "$DATA_DIR/appendonlydir/appendonly.aof.1.base.rdb"
    echo "incr" > "$DATA_DIR/appendonlydir/appendonly.aof.1.incr.aof"
    echo "user default on nopass ~* +@all" > "$DATA_DIR/users.acl"
    BACKUP_BASE_FILE="$DATA_DIR/appendonlydir/appendonly.aof.1.base.rdb"
    BACKUP_INCR_FILE="$DATA_DIR/appendonlydir/appendonly.aof.1.incr.aof"
    export PITR_DATASAFED_LIST_MODE="empty"
    export PITR_PUSH_STATUS="42"
  }

  It "does not delete tracked PITR files when archive upload fails"
    prepare_archive_pair

    When run run_pitr_backup
    The status should be failure
    The stdout should include "INFO: start to backup"
    The stderr should include "appendonly.aof.1.incr.aof"
    The path "$BACKUP_BASE_FILE" should be exist
    The path "$BACKUP_INCR_FILE" should be exist
    The path "$PITR_RM_MARKER" should not be exist
  End

  It "stops before upload or cleanup when the archive manifest cannot be written"
    prepare_archive_pair
    export PITR_PUSH_STATUS=0 PITR_DIR_MODE=present
    mkdir -p "$PITR_WORKDIR/appendonlydir/appendonly.aof.manifest"
    printf '%s\n' '#!/bin/sh' 'pwd' > "$PITR_BIN/mktemp"
    chmod +x "$PITR_BIN/mktemp"

    When run run_pitr_backup
    The status should be failure
    The stdout should include "INFO: start to backup"
    The stderr should include "appendonlydir/appendonly.aof.manifest"
    The path "$PITR_DATASAFED_LOG" should not be exist
    The path "$PITR_RM_MARKER" should not be exist
    The path "$BACKUP_BASE_FILE" should be exist
    The path "$BACKUP_INCR_FILE" should be exist
  End

  It "preserves the active manifest when archive upload fails from the data directory"
    prepare_archive_pair
    PITR_WORKDIR="$DATA_DIR"
    manifest="$DATA_DIR/appendonlydir/appendonly.aof.manifest"
    cp "$manifest" "$PITR_TMP/original.manifest"

    When run run_pitr_backup
    The status should equal 42
    The stdout should include "INFO: start to backup"
    The stderr should include "appendonly.aof.1.incr.aof"
    The contents of file "$manifest" should include "seq 2 type i"
    Assert cmp "$PITR_TMP/original.manifest" "$manifest"
  End

  Describe "failed repository listings"
    Parameters
      empty
      partial
    End
    It "does not start archiving from a failed $1 sequence listing"
      prepare_archive_pair
      export PITR_DATASAFED_LIST_MODE="start-$1" PITR_PUSH_STATUS=0
      When run run_pitr_backup
      The status should be failure
      The stderr should include "Failed to list PITR tracking directories"
      The path "$PITR_DATASAFED_LOG" should not be exist
      The path "$BACKUP_BASE_FILE" should be exist
      The path "$BACKUP_INCR_FILE" should be exist
    End

    It "does not publish a restore window from a failed $1 status listing"
      prepare_archive_pair
      export PITR_DATASAFED_LIST_MODE="status-$1" PITR_PUSH_STATUS=0 PITR_TOTAL_SIZE=20
      When run run_pitr_backup
      The status should be failure
      The stdout should include "Failed to list PITR backup start time"
      The stderr should include "appendonly.aof.1.incr.aof"
      The path "$DP_BACKUP_INFO_FILE" should not be exist
    End
  End

  It "advances after a rewrite without a prior tracking directory"
    prepare_archive_pair
    export PITR_PUSH_STATUS=0 PITR_DIR_MODE=absent
    When run run_pitr_backup
    The status should be success
    The stdout should include "next sequence: 2"
    The stderr should include "appendonly.aof.1.incr.aof"
    The path "$PITR_RM_MARKER" should not be exist
    The path "$BACKUP_BASE_FILE" should not be exist
    The path "$BACKUP_INCR_FILE" should not be exist
  End

  It "removes an existing tracking directory before deleting the local pair"
    prepare_archive_pair
    export PITR_PUSH_STATUS=0 PITR_DIR_MODE=present
    When run run_pitr_backup
    The status should be success
    The stdout should include "next sequence: 2"
    The stderr should include "appendonly.aof.1.incr.aof"
    The path "$PITR_RM_MARKER" should be exist
    The path "$BACKUP_BASE_FILE" should not be exist
    The path "$BACKUP_INCR_FILE" should not be exist
  End

  Describe "tracking directory lookup"
    Parameters
      partial
      unexpected
    End
    It "preserves both copies when the directory listing is $1"
      prepare_archive_pair
      export PITR_PUSH_STATUS=0 PITR_DIR_MODE="$1"
      When run run_pitr_backup
      The status should be failure
      The stdout should include "tracking directory"
      The stderr should include "appendonly.aof.1.incr.aof"
      The path "$PITR_RM_MARKER" should not be exist
      The path "$BACKUP_BASE_FILE" should be exist
      The path "$BACKUP_INCR_FILE" should be exist
    End
  End

  It "keeps the local pair when an existing directory cannot be removed"
    prepare_archive_pair
    export PITR_PUSH_STATUS=0 PITR_DIR_MODE=present PITR_RM_STATUS=42
    When run run_pitr_backup
    The status should equal 42
    The stdout should not include "next sequence"
    The stderr should include "appendonly.aof.1.incr.aof"
    The path "$PITR_RM_MARKER" should be exist
    The path "$BACKUP_BASE_FILE" should be exist
    The path "$BACKUP_INCR_FILE" should be exist
  End

  It "stops before selecting an archive if the restore time cannot be parsed"
    export DP_RESTORE_TIME=invalid PITR_DATASAFED_LIST_MODE=tar
    When run run_pitr_restore
    The status should be failure
    The output should be blank
    The path "$PITR_DATASAFED_LOG" should not be exist
    The path "$DATA_DIR/.kb-data-protection" should be exist
  End

  It "fails restore when no PITR archive matches the requested restore time"
    export PITR_DATASAFED_LIST_MODE="empty"

    When run run_pitr_restore
    The status should be failure
    The output should include "ERROR: No backup found for the given restore time"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The output should not include "Restore complete."
  End

  It "does not pull a stale archive from an incomplete repository listing"
    export PITR_DATASAFED_LIST_MODE="partial"
    When run run_pitr_restore
    The status should be failure
    The stdout should include "Failed to list PITR archives"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The path "$PITR_DATASAFED_LOG" should not be exist
    The output should not include "Restore complete."
  End

  Describe "unusable directory listings"
    Parameters
      empty
      partial
    End
    It "does not download files when the directory listing is $1"
      export PITR_DATASAFED_LIST_MODE="directory-$1"
      When run run_pitr_restore
      The status should be failure
      The stderr should include "Failed to list PITR directory"
      The stdout should not include "Failed to list PITR directory"
      The path "$PITR_DATASAFED_LOG" should not be exist
      The path "$DATA_DIR/.kb-data-protection" should be exist
      The output should not include "Restore complete."
    End
  End

  It "prints only relative paths on stdout while pulling a directory"
    export PITR_DATASAFED_LIST_MODE=directory-ok
    . "$PITR_SCRIPTS/common-scripts.sh"
    When run DP_pull_directory "1000.1.dir/" "$DATA_DIR"
    The status should be success
    The stdout should equal "appendonlydir/appendonly.aof.1.incr.aof
appendonlydir/appendonly.aof.manifest"
    The stderr should include "downloading 1000.1.dir/"
  End

  It "stops at the first failed directory download"
    export PITR_DATASAFED_LIST_MODE=directory-ok PITR_PULL_STATUS=42
    When run run_pitr_restore
    The status should be failure
    The stderr should include "downloading 1000.1.dir/"
    The stderr should not include "manifest"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The output should not include "Restore complete."
  End

  It "stops before truncation when pull fails after writing a valid tar"
    export PITR_DATASAFED_LIST_MODE=valid-tar PITR_PULL_STATUS=42
    touch "$PITR_WORKDIR/users.acl"
    When run run_pitr_restore
    The status should be failure
    The path "$DATA_DIR/users.acl" should be exist
    The output should not include "Expected one incremental AOF"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The output should not include "Restore complete."
  End

  It "fails restore when archive pull or extraction fails"
    export PITR_DATASAFED_LIST_MODE="tar"
    export PITR_PULL_STATUS="42"

    When run run_pitr_restore
    The status should be failure
    The stderr should include "tar:"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The output should not include "Restore complete."
  End

  It "fails restore when the selected PITR object has an unknown type"
    export PITR_DATASAFED_LIST_MODE="unknown"

    When run run_pitr_restore
    The status should be failure
    The output should include "ERROR: Unknown aof_file type: 1000.1.bad"
    The path "$DATA_DIR/.kb-data-protection" should be exist
    The output should not include "Restore complete."
  End
End
