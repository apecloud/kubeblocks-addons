# shellcheck shell=bash

Describe "MongoDB member leave"
  # shellcheck disable=SC2329
  setup() {
    fixture=$(mktemp -d "$SHELLSPEC_TMPBASE/member-leave.XXXXXX")
    export SYNCERCTL="$fixture/syncerctl" CALLS="$fixture/calls"
    export KB_LEAVE_MEMBER_POD_NAME=mongodb-2 LEAVE_RC=0
    : > "$CALLS"

    cat > "$SYNCERCTL" <<'MOCK'
#!/bin/bash
printf '%s\n' "$*" >> "$CALLS"
case "${1:-}" in
  leave)
    [[ $# == 3 ]] || exit 64
    exit "$LEAVE_RC" ;;
  *) exit 64 ;;
esac
MOCK

    chmod +x "$SYNCERCTL"
  }
  BeforeEach setup

  # shellcheck disable=SC2329
  cleanup() {
    rm -r "$fixture"
  }
  AfterEach cleanup

  Context "pod name"
    Parameters:value unset empty
    It "rejects an $1 pod name without calling syncerctl"
      if [[ "$1" == unset ]]; then
        unset KB_LEAVE_MEMBER_POD_NAME
      else
        export KB_LEAVE_MEMBER_POD_NAME=''
      fi
      When run bash ../scripts/mongodb-member-leave.sh
      The status should equal 1
      The stderr should include "KB_LEAVE_MEMBER_POD_NAME is required"
      The contents of file "$CALLS" should equal ''
    End
  End

  It "calls leave once for the requested pod"
    When run bash ../scripts/mongodb-member-leave.sh
    The status should be success
    The contents of file "$CALLS" should equal 'leave --instance mongodb-2'
  End

  It "allows the departing pod to run leave for itself"
    export POD_NAME=mongodb-2 HOSTNAME=mongodb-2
    When run bash ../scripts/mongodb-member-leave.sh
    The status should be success
    The contents of file "$CALLS" should equal 'leave --instance mongodb-2'
  End

  Context "leave failure"
    Parameters:value 1 7
    It "propagates exit code $1 without retrying"
      export LEAVE_RC="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should equal "$1"
      The contents of file "$CALLS" should equal 'leave --instance mongodb-2'
    End
  End
End
