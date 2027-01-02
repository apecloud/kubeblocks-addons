# shellcheck shell=bash
# shellcheck disable=SC2034
# The script runs an infinite archive loop at top level, so the functions are
# extracted with an awk shim instead of Include.

Describe "dataprotection/mongo-pitr-backup.sh"

  setup() {
    tmpdir=$(mktemp -d -t mongodb-pitr-backup-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CALL_LOG="${tmpdir}/calls.log"
    : > "${CALL_LOG}"
    NOW_FILE="${tmpdir}/now"
    echo 1000000 > "${NOW_FILE}"
    DP_BACKUP_INFO_FILE="${tmpdir}/backup.info"
    DP_DATASAFED_BIN_PATH="${bindir}"
    DP_BACKUP_BASE_PATH="/mongodb-test/backup-name"
    DP_TTL_SECONDS=604800
    export PATH CALL_LOG NOW_FILE DP_BACKUP_INFO_FILE DP_DATASAFED_BIN_PATH DP_BACKUP_BASE_PATH DP_TTL_SECONDS
    unset DATASAFED_EXPIRED_FILES 2>/dev/null || true

    write_stubs
    build_shim

    # globals normally assigned by the script's top-level code
    old_size=0
    global_last_status_time=0
    global_status_interval=30
    global_last_purge_time=1000000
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
case "$*" in
  stat*)
    # purged files shrink the repository
    if grep -q '^datasafed rm' "${CALL_LOG}"; then echo "TotalSize: 2048"; else echo "TotalSize: 4096"; fi
    ;;
  *--older-than*) printf '%s' "${DATASAFED_EXPIRED_FILES}" ;;
  list*) echo "/oplog_005/oplog_1767225600.1_1767225900.1.zst" ;;
esac
EOF
    cat > "${bindir}/date" <<'EOF'
#!/bin/sh
case "$*" in
  +%s) cat "${NOW_FILE}" ;;
  *@1767225600*) echo "2026-01-01T00:00:00Z" ;;
  *@1767225900*) echo "2026-01-01T00:05:00Z" ;;
esac
EOF
    chmod +x "${bindir}/datasafed" "${bindir}/date"
  }

  build_shim() {
    shim="${tmpdir}/shim.sh"
    awk '/^[a-zA-Z_]+[(][)] ?[{]/ { capture=1 } capture { print } capture && /^[}]/ { capture=0 }' \
      ../dataprotection/mongo-pitr-backup.sh > "${shim}"
    # shellcheck disable=SC1091
    . ../dataprotection/common-scripts-for-archive-oplog.sh
    # shellcheck disable=SC1090
    . "${shim}"
  }

  # runs the listing part of the archive loop once per 5 seconds
  archive_rounds() {
    for _ in $(seq 1 "$1"); do
      dump_start_and_stop_time
      purge_expired_files
      echo $(($(cat "${NOW_FILE}") + 5)) > "${NOW_FILE}"
    done
  }

  stat_calls() {
    grep -c "^datasafed stat" "${CALL_LOG}" || true
  }

  purge_calls() {
    grep -c "^datasafed list.*--older-than" "${CALL_LOG}" || true
  }

  It "saves the backup status on the first round"
    When call archive_rounds 1
    The status should eq 0
    The contents of file "${DP_BACKUP_INFO_FILE}" should include '"totalSize":"4096","timeRange":{"start":"2026-01-01T00:00:00Z","end":"2026-01-01T00:05:00Z"}'
  End

  It "gets the repository size once per status interval"
    When call archive_rounds 12
    The status should eq 0
    The result of function stat_calls should eq 2
  End

  It "checks for expired files once per purge interval when nothing expired"
    When call archive_rounds 25
    The status should eq 0
    The result of function purge_calls should eq 2
  End

  It "saves the time range again right after a purge"
    export DATASAFED_EXPIRED_FILES="/oplog_005/oplog_1.1_2.1.zst"
    global_last_purge_time=$((1000000 - 60))
    When call archive_rounds 2
    The output should include "cleanup expired oplog files"
    The contents of file "${DP_BACKUP_INFO_FILE}" should include '"totalSize":"2048","timeRange":{"start":"2026-01-01T00:00:00Z","end":"2026-01-01T00:05:00Z"}'
  End
End
