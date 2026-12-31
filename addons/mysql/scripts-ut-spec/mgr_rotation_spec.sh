# shellcheck shell=bash

Describe "MGR text log rotation"
  check_reopen() (
    source ../scripts/rotate.sh
    state=$(mktemp -d) || return 1
    trap 'rm -f -- "$state/pending-error" "$state/rotated"; rmdir "$state"' EXIT
    touch "$state/pending-error"
    logrotate() { touch "$state/rotated"; }
    timeout() { return 1; }
    if rotate_once; then return 1; fi
    [[ -e "$state/pending-error" && ! -e "$state/rotated" ]] || return 1
    timeout() { [[ "$*" == *"--user=kblogrotate --connect-timeout=3 flush-logs error" ]]; }
    rotate_once || return 1
    [[ ! -e "$state/pending-error" && -e "$state/rotated" ]] || return 1
    if reopen binary; then return 1; fi
    return 0
  )

  It "retries the pending stream before rotating and rejects binary logs"
    When call check_reopen
    The status should be success
  End
End
