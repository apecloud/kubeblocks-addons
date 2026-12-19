# shellcheck shell=bash

Describe "MongoDB member leave"
  # shellcheck disable=SC2329
  setup() {
    fixture=$(mktemp -d "$SHELLSPEC_TMPBASE/member-leave.XXXXXX")
    export SYNCERCTL="$fixture/syncerctl"
    export PATH="$fixture:$PATH" KB_LEAVE_MEMBER_POD_NAME=mongodb-2
    export PROBES="$fixture/probes" LEAVES="$fixture/leaves"
    : > "$PROBES"
    : > "$LEAVES"
    export ROLE='' ROLE_RC=0 LEAVE_RC=0 TIMEOUT_AT=''

    cat > "$fixture/timeout" <<'MOCK'
#!/bin/bash
echo "$1 ${2##*/}" >> "$PROBES"
[[ "$1" != "$TIMEOUT_AT" ]] || exit 124
shift
exec "$@"
MOCK

    cat > "$SYNCERCTL" <<'MOCK'
#!/bin/bash
case "$1" in
  getrole)
    echo "$*" >> "$PROBES"
    printf '%s\n' "$ROLE"
    exit "$ROLE_RC" ;;
  leave)
    echo "$*" >> "$LEAVES"
    [[ $# == 3 ]] || exit 64
    exit "$LEAVE_RC" ;;
  *) exit 64 ;;
esac
MOCK

    chmod +x "$fixture/timeout" "$SYNCERCTL"
  }
  BeforeEach setup

  # shellcheck disable=SC2329
  cleanup() {
    rm -r "$fixture"
  }
  AfterEach cleanup

  Context "pod name"
    Parameters:value unset empty
    It "rejects an $1 pod name before querying the role"
      if [[ "$1" == unset ]]; then
        unset KB_LEAVE_MEMBER_POD_NAME
      else
        export KB_LEAVE_MEMBER_POD_NAME=''
      fi
      When run bash ../scripts/mongodb-member-leave.sh
      The status should equal 1
      The stderr should include "KB_LEAVE_MEMBER_POD_NAME is required"
      The contents of file "$PROBES" should equal ''
      The contents of file "$LEAVES" should equal ''
    End
  End

  Context "non-primary roles"
    Parameters:value secondary recovering startup startup2 rollback removed arbiter
    It "allows $1 to leave with the requested instance"
      export ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be success
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
    End
  End

  Context "unsafe roles"
    Parameters:value '' primary unknown down unexpected $'secondary\nprimary'
    It "rejects role '$1'"
      export ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should equal 1
      The stderr should include "role '$1'"
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal ''
    End
  End

  Context "failed getrole"
    Parameters:value '' secondary
    It "blocks leave even with stdout '$1'"
      export ROLE_RC=17 ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should equal 17
      The stderr should include "getrole failed with exit code 17"
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal ''
    End
  End

  It "rejects a getrole timeout"
    export TIMEOUT_AT=5s
    When run bash ../scripts/mongodb-member-leave.sh
    The status should equal 124
    The stderr should include "getrole failed with exit code 124"
    The contents of file "$PROBES" should equal "5s syncerctl"
    The contents of file "$LEAVES" should equal ''
  End

  It "propagates leave failure without retrying"
    export ROLE=secondary LEAVE_RC=23
    When run bash ../scripts/mongodb-member-leave.sh
    The status should equal 23
    The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
  End
End
