# shellcheck shell=bash
# shellcheck disable=SC2034,SC2317,SC2329

Describe "TiDB continuous backup PITR monitor"
  __SOURCED__=1
  Include ../dataprotection/backup-pitr.sh
  unset __SOURCED__

  setup() {
    # Command substitutions run in subshells, so record calls in a shared file.
    calls="$SHELLSPEC_TMPBASE/pitr-calls"
    : > "$calls"
    : > "$calls.status"
    : > "$calls.start"
    : > "$calls.stop"
    mode=success
    start_rc=0
    signal=""
    PD_ADDRESS=pd:2379
    BR_EXTRA_ARGS=""
    DP_BACKUP_BASE_PATH=/backup
    ENDPOINT=http://minio:9000

    /br() {
      printf '%s ' "$2" >> "$calls"
      printf '%s\n' "$*" > "$calls.$2"
      case "$2" in
        status)
          case "$mode" in
            fail) return 1 ;;
            transient) [[ $(<"$calls") == "status " ]] && return 1 ;;
            attach) [[ $(<"$calls") != "status " ]] && return 1 ;;
          esac
          echo "  start: 2026-07-23 00:00:00 +0000"
          if [[ "$mode" != missing ]]; then
            echo "  checkpoint[global]: 2026-07-23 00:05:00 +0000; gap=1m"
          fi
          ;;
        start) mode=success; return "$start_rc" ;;
        stop) return 17 ;;
      esac
    }

    date() {
      case "$2" in
        "2026-07-23 00:00:00 +0000") echo "2026-07-23T00:00:00Z" ;;
        "2026-07-23 00:05:00 +0000") echo "2026-07-23T00:05:00Z" ;;
        "") echo "2026-07-23T00:00:00Z" ;; # GNU date accepts an empty string.
        *) return 1 ;;
      esac
    }

    setStorageVar() { :; }
    buildStorageURL() { printf 's3://bucket%s' "$1"; }
    datasafed() { echo "TotalSize: 128"; }
    DP_save_backup_status_info() {
      printf 'save(%s,%s,%s) ' "$1" "$2" "$3" >> "$calls"
    }

    sleep() {
      printf 'sleep%s ' "$1" >> "$calls"
      if [[ "$1" == 20 ]]; then
        [[ -n "$signal" ]] || exit 0
        mode=fail
        # Signal the monitor subshell, since $$ identifies the test runner.
        sh -c 'kill -s "$1" "$PPID"' sh "$signal"
        exit 1
      fi
    }
  }
  BeforeEach 'setup'

  saved="save(128,2026-07-23T00:00:00Z,2026-07-23T00:05:00Z)"
  retries="status sleep2 status sleep2 status"

  monitor() (
    # shellcheck disable=SC1091
    source ../dataprotection/backup-pitr.sh
  )

  It "recovers after a transient failure"
    mode=transient
    When call save_backup_status_with_retry
    The status should be success
    The stderr should include "attempt 1/3"
    The stdout should include "total_size: 128"
    The contents of file "$calls" should equal "status sleep2 status $saved "
  End

  It "exhausts three attempts without saving or stopping"
    mode=fail
    When call save_backup_status_with_retry
    The status should be failure
    The stderr should include "attempt 3/3"
    The contents of file "$calls" should equal "$retries "
  End

  It "rejects a missing global checkpoint before saving"
    mode=missing
    When call save_backup_status
    The status should be failure
    The contents of file "$calls" should equal "status "
  End

  It "attaches and preserves the task on monitor failure"
    mode=attach
    When call monitor
    The status should be failure
    The stderr should include "attempt 3/3"
    The stdout should include "total_size: 128"
    The contents of file "$calls" should equal "status $saved $retries "
  End

  It "starts only after three failed probes and monitors the new task"
    mode=fail
    When call monitor
    The status should be success
    The stderr should include "attempt 3/3"
    The stdout should include "total_size: 128"
    The contents of file "$calls" should equal "$retries start status $saved sleep20 "
  End

  It "exits without stopping when start fails"
    mode=fail
    start_rc=9
    When call monitor
    The status should equal 1
    The stderr should include "attempt 3/3"
    The contents of file "$calls" should equal "$retries start "
  End

  It "passes BR_EXTRA_ARGS to log status, start and stop"
    mode=fail
    signal=TERM
    BR_EXTRA_ARGS="--s3.provider alibaba"
    When call monitor
    The status should equal 17
    The stderr should include "attempt 3/3"
    The stdout should include "total_size: 128"
    The contents of file "$calls.status" should include "$BR_EXTRA_ARGS"
    The contents of file "$calls.start" should include "--storage s3://bucket/backup --s3.endpoint $ENDPOINT $BR_EXTRA_ARGS"
    The contents of file "$calls.stop" should include "--storage s3://bucket/backup --s3.endpoint $ENDPOINT $BR_EXTRA_ARGS"
  End

  Parameters
    TERM
    INT
  End
  It "returns stop's status on $1 even when the final save fails"
    signal=$1
    When call monitor
    The status should equal 17
    The stdout should include "total_size: 128"
    The contents of file "$calls" should equal "status $saved status $saved sleep20 status stop "
  End
End
