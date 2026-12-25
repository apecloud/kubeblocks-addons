# shellcheck shell=bash
# Tests the retry/error-handling contract of dataprotection/wal-g-archive.sh.
# The ActionSet wrapper deliberately does NOT set -e for this script (see
# actionset-wal-g-pitr.yaml): these branches must be reachable and correct.
#
# The script runs an infinite archive loop at top level, so the functions are
# extracted with an awk shim instead of Include.

Describe "dataprotection/wal-g-archive.sh"

  setup() {
    tmpdir=$(mktemp -d -t pg-walg-archive-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CALL_LOG="${tmpdir}/calls.log"
    : > "${CALL_LOG}"

    VOLUME_DATA_DIR="${tmpdir}/data"
    LOG_DIR="${tmpdir}/data/pgroot/data/pg_wal"
    KB_BACKUP_WORKDIR="${tmpdir}/data/kb-backup"
    DP_BACKUP_INFO_FILE="${tmpdir}/backup.info"
    UPLOAD_MISSING_LOGS_RETRY_INTERVAL=180
    DP_TARGET_POD_NAME="pod-0"
    TARGET_POD_ROLE="primary"
    mkdir -p "${VOLUME_DATA_DIR}/wal-g/env" "${LOG_DIR}/archive_status"
    echo "conf" > "${VOLUME_DATA_DIR}/wal-g/env/WALG_DATASAFED_CONFIG"
    export PATH CALL_LOG VOLUME_DATA_DIR LOG_DIR KB_BACKUP_WORKDIR \
      DP_BACKUP_INFO_FILE UPLOAD_MISSING_LOGS_RETRY_INTERVAL \
      DP_TARGET_POD_NAME TARGET_POD_ROLE
    unset WALG_EXIT WALG_FAIL_SEGMENT PSQL_EXIT 2>/dev/null || true

    write_stubs
    build_shim

    # globals normally assigned by the script's top-level code
    PSQL="psql -h localhost -U postgres -d postgres"
    global_backup_in_secondary="f"
    GLOBAL_OLD_SIZE=0
  }

  cleanup() {
    rm -rf "${tmpdir}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  write_stubs() {
    # wal-g is invoked by absolute path, so the stub lives there
    cat > "${VOLUME_DATA_DIR}/wal-g/wal-g" <<'EOF'
#!/bin/sh
printf 'wal-g %s\n' "$*" >> "${CALL_LOG}"
if [ "${2##*/}" = "${WALG_FAIL_SEGMENT:-}" ]; then exit 41; fi
exit "${WALG_EXIT:-0}"
EOF
    # the script invokes wal-g through envdir (daemontools), which the test
    # host may not have: pass through to the wrapped command, skipping the dir
    cat > "${bindir}/envdir" <<'EOF'
#!/bin/sh
shift
exec "$@"
EOF
    chmod +x "${bindir}/envdir"
    cat > "${bindir}/psql" <<'EOF'
#!/bin/sh
printf 'psql %s\n' "$*" >> "${CALL_LOG}"
if [ "${PSQL_EXIT:-0}" -ne 0 ]; then exit "${PSQL_EXIT}"; fi
echo "f"
EOF
    cat > "${bindir}/datasafed" <<'EOF'
#!/bin/sh
printf 'datasafed %s\n' "$*" >> "${CALL_LOG}"
case "$1" in
  stat) echo "TotalSize 0" ;;
esac
EOF
    # `date -r <file> +%s` is GNU-only; make it portable for local macOS runs
    cat > "${bindir}/date" <<'EOF'
#!/bin/sh
if [ "$1" = "-r" ]; then
  f=$2
  # GNU form first: on GNU, `stat -f %m <file>` is not an error — it prints
  # the filesystem mount point — so a BSD-first chain returns garbage.
  stat -c %Y "$f" 2>/dev/null || stat -f %m "$f"
else
  exec /bin/date "$@"
fi
EOF
    chmod +x "${VOLUME_DATA_DIR}/wal-g/wal-g" "${bindir}/psql" "${bindir}/datasafed" "${bindir}/date"
  }

  build_shim() {
    shim="${tmpdir}/shim.sh"
    awk '/^function [a-zA-Z_]/ { capture=1 } capture { print } capture && /^\}/ { capture=0 }' \
      ../dataprotection/wal-g-archive.sh > "${shim}"
    # shellcheck disable=SC1090
    . ../dataprotection/common-scripts.sh
    # shellcheck disable=SC1090
    . "${shim}"
  }

  call_log() {
    cat "${CALL_LOG}"
  }

  wal_g_call_count() {
    awk '/^wal-g / { calls++ } END { print calls + 0 }' "${CALL_LOG}"
  }

  run_archive_round() (
    # Match the ActionSet wrapper, including when called outside a When block.
    set +e
    set -o pipefail
    check_pg_process() { :; }
    save_backup_status() { echo status-published >> "${CALL_LOG}"; }
    sleep() { exit 0; }
    eval "$(sed -n '/^while true; do$/,$p' ../dataprotection/wal-g-archive.sh)"
  )

  Describe "uploadMissingLogs()"
    ready_wal() {
      touch "${LOG_DIR}/$1" "${LOG_DIR}/archive_status/$1.ready"
    }

    It "rescues later WALs but withholds status if an earlier push failed"
      ready_wal 000000010000000000000002
      ready_wal 000000010000000000000003
      export WALG_FAIL_SEGMENT=000000010000000000000002
      When run run_archive_round
      The status should eq 0
      The output should include "Failed to upload 000000010000000000000002"
      The path "${LOG_DIR}/archive_status/000000010000000000000002.ready" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000003.done" should be exist
      The result of function call_log should not include "status-published"
    End

    It "withholds status while a pending segment is in backoff"
      ready_wal 000000010000000000000002
      touch "${LOG_DIR}/archive_status/000000010000000000000002.uploading"
      When run run_archive_round
      The status should eq 0
      The output should include "Skipping"
      The result of function wal_g_call_count should eq 0
      The result of function call_log should not include "status-published"
    End

    It "publishes again after a pending segment is successfully retried"
      ready_wal 000000010000000000000002
      WALG_EXIT=41 run_archive_round >/dev/null
      : > "${CALL_LOG}"
      UPLOAD_MISSING_LOGS_RETRY_INTERVAL=0
      When run run_archive_round
      The status should eq 0
      The output should include "WAL-G upload succeeded"
      The result of function wal_g_call_count should eq 1
      The result of function call_log should include "status-published"
      The path "${LOG_DIR}/archive_status/000000010000000000000002.done" should be exist
    End

    It "does not publish on shutdown when a WAL push fails"
      ready_wal 000000010000000000000002
      export PSQL_EXIT=1 WALG_EXIT=41
      sleep() { :; }
      save_backup_status() { echo BAD-status; }
      When run check_pg_process
      The status should eq 1
      The output should include "Failed to upload"
      The output should not include "BAD-status"
    End

    It "publishes on shutdown after the last pending WAL succeeds"
      ready_wal 000000010000000000000002
      export PSQL_EXIT=1
      sleep() { :; }
      save_backup_status() { echo status-published; }
      When run check_pg_process
      The status should eq 1
      The output should include "status-published"
      The path "${LOG_DIR}/archive_status/000000010000000000000002.done" should be exist
    End

    It "reports an unreadable ready directory instead of treating it as empty"
      find() { return 1; }
      When call uploadMissingLogs
      The status should be failure
      The output should include "Cannot list ready WAL files"
    End

    Describe "when find returns a ready WAL and then fails"
      partial_scan() {
        segment=000000010000000000000003
        ready_wal "${segment}"
        find() {
          if [[ $3 == '*.ready' ]]; then
            echo "${LOG_DIR}/archive_status/${segment}.ready"
            return 1
          fi
          command find "$@"
        }
      }
      BeforeEach 'partial_scan'

      It "uploads the found WAL and withholds status during polling"
        When run run_archive_round
        The status should eq 0
        The output should include "Cannot list ready WAL files"
        The result of function wal_g_call_count should eq 1
        The result of function call_log should include "wal-g wal-push ${LOG_DIR}/${segment}"
        The path "${LOG_DIR}/archive_status/${segment}.ready" should not be exist
        The path "${LOG_DIR}/archive_status/${segment}.done" should be exist
        The result of function call_log should not include "status-published"
      End

      It "uploads the found WAL and withholds status on shutdown"
        export PSQL_EXIT=1
        sleep() { :; }
        save_backup_status() { echo status-published >> "${CALL_LOG}"; }
        When run check_pg_process
        The status should eq 1
        The output should include "Cannot list ready WAL files"
        The result of function wal_g_call_count should eq 1
        The result of function call_log should include "wal-g wal-push ${LOG_DIR}/${segment}"
        The path "${LOG_DIR}/archive_status/${segment}.ready" should not be exist
        The path "${LOG_DIR}/archive_status/${segment}.done" should be exist
        The result of function call_log should not include "status-published"
      End
    End

    It "succeeds when the archive status directory is empty"
      When call uploadMissingLogs
      The status should eq 0
      The result of function wal_g_call_count should eq 0
    End

    Describe "with a large backlog and no writable temporary storage"
      upload_backlog() {
        local out rc=0
        # ShellSpec captures output in a file, so use a pipe inside the limit.
        out=$(limited_upload "$@" 2>&1) || rc=$?
        printf '%s\n' "${out}"
        return "${rc}"
      }

      limited_upload() (
        # 900 paths of over 80 bytes each. Include spaces and a literal glob.
        LOG_DIR="${tmpdir}/pg wal [archive] with a long directory name"
        find() {
          local i
          for ((i=1; i<=900; i++)); do
            printf '%s/archive_status/%024d.ready\n' "${LOG_DIR}" "$i"
          done
        }
        # Keep tracking, uploads and logs in memory under the file size limit.
        touch() { :; }
        rm() { :; }
        DP_log() { :; }
        local count=0 expected
        envdir() {
          printf -v expected '%s/%024d' "${LOG_DIR}" "$((++count))"
          [[ $3 == wal-push && $4 == "${expected}" ]]
        }

        export TMPDIR="${tmpdir}/readonly"
        mkdir "${TMPDIR}" && chmod 500 "${TMPDIR}" || return 1
        # Bash may fall back to /tmp, and root can bypass directory permissions.
        trap '' XFSZ
        ulimit -f 0 || return 1
        uploadMissingLogs "$@" || return 1
        printf '%d\n' "${count}"
      )

      It "uploads every pending WAL during polling"
        When call upload_backlog
        The status should eq 0
        The output should eq 900
      End

      It "uploads every pending WAL during final flush"
        When call upload_backlog final-flush
        The status should eq 0
        The output should eq 900
      End
    End

    It "withholds status if the manual ready-to-done rename fails"
      ready_wal 000000010000000000000002
      mv() { return 17; }
      When run run_archive_round
      The status should eq 0
      The output should include "Failed to manually rename"
      The path "${LOG_DIR}/archive_status/000000010000000000000002.ready" should be exist
      The result of function call_log should not include "status-published"
    End

    fail_tracking() {
      printf '%s\n' '#!/bin/sh' 'exit 1' > "${bindir}/touch"
      chmod +x "${bindir}/touch"
      hash -r  # ready_wal may already have cached the system touch.
    }

    It "reports a tracking file creation failure before calling WAL-G"
      ready_wal 000000010000000000000002
      fail_tracking
      When call uploadMissingLogs
      The status should eq 1
      The output should include "Cannot track"
      The result of function wal_g_call_count should eq 0
      The path "${LOG_DIR}/archive_status/000000010000000000000002.ready" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000002.uploading" should not be exist
    End

    It "rescues an untracked WAL once on shutdown without publishing status"
      ready_wal 000000010000000000000002
      fail_tracking
      export PSQL_EXIT=1
      sleep() { :; }
      save_backup_status() { echo status-published; }
      When run check_pg_process
      The status should eq 1
      The output should include "Cannot track"
      The output should not include "status-published"
      The result of function wal_g_call_count should eq 1
      The path "${LOG_DIR}/archive_status/000000010000000000000002.done" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000002.ready" should not be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000002.uploading" should not be exist
    End

    It "keeps the .ready file and the tracking file when wal-push fails"
      touch "${LOG_DIR}/000000010000000000000001"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
      export WALG_EXIT=1
      When call uploadMissingLogs
      The status should be failure
      The output should include "Failed to upload 000000010000000000000001"
      The path "${LOG_DIR}/archive_status/000000010000000000000001.ready" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000001.uploading" should be exist
    End

    It "renames .ready to .done and clears tracking when wal-push succeeds"
      touch "${LOG_DIR}/000000010000000000000001"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
      When call uploadMissingLogs
      The status should eq 0
      The output should include "WAL-G upload succeeded for 000000010000000000000001"
      The path "${LOG_DIR}/archive_status/000000010000000000000001.done" should be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000001.ready" should not be exist
      The path "${LOG_DIR}/archive_status/000000010000000000000001.uploading" should not be exist
    End

    It "skips files with a recent tracking file instead of retrying immediately"
      touch "${LOG_DIR}/000000010000000000000001"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.ready"
      touch "${LOG_DIR}/archive_status/000000010000000000000001.uploading"
      When call uploadMissingLogs
      The status should be failure
      The output should include "Skipping 000000010000000000000001 - recent upload attempt in progress"
      The result of function call_log should not include "wal-g"
    End
  End

  Describe "check_pg_process()"
    It "retries the probe and survives a single psql failure round-trip"
      # psql succeeds and reports pg_is_in_recovery=f matching primary role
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

  Describe "config_wal_g()"
    It "exits when the wal-g binary is missing"
      rm -f "${VOLUME_DATA_DIR}/wal-g/wal-g"
      When run config_wal_g "some/path"
      The status should be failure
      The output should include "wal-g binary not found"
    End
  End
End
