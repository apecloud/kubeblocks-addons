# shellcheck shell=bash
# Tests the error contract of dataprotection/postgresql-pitr-backup.sh.
# The ActionSet wrapper deliberately does NOT set -e for this script (see
# actionset-postgresql-pitr.yaml): upload failures must be tolerated per file,
# and a failed upload must never mark the WAL segment as .done.
#
# The script runs an infinite archive loop at top level, so the functions are
# extracted with an awk shim instead of Include.

Describe "dataprotection/postgresql-pitr-backup.sh"

  setup() {
    tmpdir=$(mktemp -d -t pg-pitr-backup-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CALL_LOG="${tmpdir}/calls.log"
    : > "${CALL_LOG}"

    LOG_DIR="${tmpdir}/pg_wal"
    KB_BACKUP_WORKDIR="${tmpdir}/kb-backup"
    DP_BACKUP_INFO_FILE="${tmpdir}/backup.info"
    DP_TARGET_POD_NAME="pod-0"
    TARGET_POD_ROLE="primary"
    mkdir -p "${LOG_DIR}/archive_status"
    DP_TTL_SECONDS=604800
    export DP_TTL_SECONDS PATH CALL_LOG LOG_DIR KB_BACKUP_WORKDIR DP_BACKUP_INFO_FILE \
      DP_TARGET_POD_NAME TARGET_POD_ROLE
    unset DATASAFED_PUSH_EXIT DATASAFED_STAT_OUT DATASAFED_EXPIRED_FILES PSQL_EXIT 2>/dev/null || true

    write_stubs
    build_shim

    # globals normally assigned by the script's top-level code
    PSQL="psql -h localhost -U postgres -d postgres"
    global_backup_in_secondary="f"
    global_old_size=0
    global_stop_time=
    global_repo_changed=true
    global_last_purge_time=$(date +%s)
  }

  cleanup() {
    rm -rf "${tmpdir}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  write_stubs() {
    cat > "${bindir}/datasafed" <<'EOF'
#!/bin/sh
printf 'datasafed %s\n' "$*" >> "${CALL_LOG}"
case "$1" in
  push)
    exit "${DATASAFED_PUSH_EXIT:-0}"
    ;;
  stat)
    echo "${DATASAFED_STAT_OUT-TotalSize 0}"
    ;;
  list)
    case "$*" in *--older-than*) printf '%s' "${DATASAFED_EXPIRED_FILES}" ;; esac
    ;;
esac
EOF
    cat > "${bindir}/psql" <<'EOF'
#!/bin/sh
printf 'psql %s\n' "$*" >> "${CALL_LOG}"
if [ "${PSQL_EXIT:-0}" -ne 0 ]; then exit "${PSQL_EXIT}"; fi
echo "f"
EOF
    cat > "${bindir}/pg_waldump" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "${bindir}/datasafed" "${bindir}/psql" "${bindir}/pg_waldump"
  }

  build_shim() {
    shim="${tmpdir}/shim.sh"
    awk '/^function [a-zA-Z_]/ { capture=1 } capture { print } capture && /^\}/ { capture=0 }' \
      ../dataprotection/postgresql-pitr-backup.sh > "${shim}"
    # shellcheck disable=SC1090
    . ../dataprotection/common-scripts.sh
    # shellcheck disable=SC1090
    . "${shim}"
  }

  call_log() {
    cat "${CALL_LOG}"
  }

  Describe "upload_wal_log()"
    It "does not mark the WAL segment done when the upload fails"
      touch "${LOG_DIR}/000000010000000000000001"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
      export DATASAFED_PUSH_EXIT=1
      When call upload_wal_log
      The status should eq 0
      The output should include "failed to upload 000000010000000000000001, keeping 000000010000000000000001.ready for retry"
      The path "${LOG_DIR}/archive_status/000000010000000000000001.ready" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000001.done" should not be exist
    End

    It "marks the WAL segment done after a successful upload"
      touch "${LOG_DIR}/000000010000000000000001"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
      When call upload_wal_log
      The status should eq 0
      The output should include "upload 000000010000000000000001"
      The path "${LOG_DIR}/archive_status/000000010000000000000001.done" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000001.ready" should not be exist
    End

    It "fails with a clear error when LOG_DIR is not accessible"
      export LOG_DIR="${tmpdir}/does-not-exist"
      When call upload_wal_log
      The status should be failure
      The output should include "failed to cd to ${LOG_DIR}"
      The error should include "No such file or directory"
    End
  End

  Describe "repository listing"
    stat_calls() {
      grep -c "^datasafed stat" "${CALL_LOG}" || true
    }

    purge_calls() {
      grep -c "^datasafed list.*--older-than" "${CALL_LOG}" || true
    }

    # each argument is the time elapsed since the last purge check
    archive_rounds() {
      for elapsed in "$@"; do
        global_last_purge_time=$(($(date +%s) - elapsed))
        upload_wal_log
        save_backup_status
        purge_expired_files
      done
    }

    It "gets the repository size once while nothing changes"
      When call archive_rounds 0 0 0
      The status should eq 0
      The result of function stat_calls should eq 1
    End

    It "gets the repository size again after a WAL is uploaded"
      upload_between_rounds() {
        archive_rounds 0 0
        touch "${LOG_DIR}/000000010000000000000001"
        touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
        archive_rounds 0 0
      }
      When call upload_between_rounds
      The output should include "upload 000000010000000000000001"
      The result of function stat_calls should eq 2
    End

    It "retries on the next round when the repository size is unavailable"
      export DATASAFED_STAT_OUT=""
      When call archive_rounds 0 0
      The status should eq 0
      The result of function stat_calls should eq 2
    End

    It "checks for expired files once per interval when nothing expired"
      purge_twice() {
        global_last_purge_time=$(($(date +%s) - 600))
        purge_expired_files
        purge_expired_files
      }
      When call purge_twice
      The status should eq 0
      The result of function purge_calls should eq 1
    End

    It "saves the backup status again after a purge"
      export DATASAFED_EXPIRED_FILES="/20260101/000000010000000000000001.zst"
      When call archive_rounds 600 0
      The output should include "cleanup expired wal-log files"
      # before the purge, by the purge itself, and on the round after it
      The result of function stat_calls should eq 3
    End
  End

  Describe "check_pg_process()"
    It "passes when the probe matches the expected role"
      When call check_pg_process
      The status should eq 0
    End

    It "rescues remaining WALs and exits 1 after three failed probes"
      export PSQL_EXIT=1
      When run check_pg_process
      The status should be failure
      The output should include "retry detection!"
      The output should include "Before switching to a new instance, back up any remaining WAL logs."
    End
  End
End
