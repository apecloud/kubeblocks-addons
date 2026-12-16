# shellcheck shell=bash

Describe "MongoDB member leave"
  # shellcheck disable=SC2329
  setup() {
    fixture=$(mktemp -d "$SHELLSPEC_TMPBASE/member-leave.XXXXXX")
    export SCRIPTS_BASE_PATH="$fixture" SYNCERCTL="$fixture/syncerctl"
    export PATH="$fixture:$PATH" KB_LEAVE_MEMBER_POD_NAME=mongodb-2
    export PROBES="$fixture/probes" LEAVES="$fixture/leaves"
    : > "$PROBES"
    : > "$LEAVES"
    export ROLE='' ROLE_RC=0 LEAVE_RC=0 TIMEOUT_AT=''
    export MONGOSH_RC=0 CLIENT_RC=0 CLIENT_OUTPUT='__KB_LEAVE_ISMASTER__non-primary' CLIENT_STDERR=''
    export TLS_ENABLED=false
    unset SERVICE_PORT KB_SERVICE_PORT MONGODB_SERVICE_VERSION

    # Both ConfigMaps embed the client helpers in mongodb-common.sh.
    export SCRIPT_DIR="$PWD/../scripts"
    cat > "$fixture/mongodb-common.sh" <<'MOCK'
echo common >> "$PROBES"
. "$SCRIPT_DIR/mongodb-client.sh"
. "$SCRIPT_DIR/mongodb-common.sh"
MOCK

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
    printf '%b\n' "$ROLE"
    exit "$ROLE_RC" ;;
  leave)
    echo "$*" >> "$LEAVES"
    [[ $# == 3 ]] || exit 64
    exit "$LEAVE_RC" ;;
  *) exit 64 ;;
esac
MOCK

    cat > "$fixture/mongosh" <<'MOCK'
#!/bin/bash
if [[ "$1" == --version ]]; then
  echo "${0##*/} --version" >> "$PROBES"
  exit "$MONGOSH_RC"
fi
# Preserve argument boundaries so a single string of TLS flags cannot pass.
IFS='|'
printf '%s\n' "${*:1:$#-1}" > "$SCRIPTS_BASE_PATH/args"
printf '%s\n' "${!#}" > "$SCRIPTS_BASE_PATH/query"
printf '%b' "$CLIENT_OUTPUT"
printf '%s' "$CLIENT_STDERR" >&2
exit "$CLIENT_RC"
MOCK
    ln -s mongosh "$fixture/mongo"
    chmod +x "$fixture/timeout" "$SYNCERCTL" "$fixture/mongosh"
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
      The status should be failure
      The stderr should include "KB_LEAVE_MEMBER_POD_NAME"
      The contents of file "$PROBES" should equal ''
      The contents of file "$LEAVES" should equal ''
    End
  End

  Context "non-primary roles"
    Parameters:value secondary recovering startup startup2 rollback removed arbiter
    It "allows $1 without loading common or probing MongoDB"
      export ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be success
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
    End
  End

  Context "unsafe roles"
    Parameters:value primary unknown down unexpected 'secondary\nprimary'
    It "rejects role '$1' without a fallback"
      export ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be failure
      The stderr should include "role"
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal ''
    End
  End

  Context "failed getrole"
    Parameters:value '' secondary
    It "blocks leave even with stdout '$1'"
      export ROLE_RC=17 ROLE="$1"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be failure
      The stderr should include "getrole failed with exit code 17"
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole'
      The contents of file "$LEAVES" should equal ''
    End
  End

  It "rejects a getrole timeout without a fallback"
    export TIMEOUT_AT=5s
    When run bash ../scripts/mongodb-member-leave.sh
    The status should be failure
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

  Context "when getrole succeeds with an empty role"
    It "allows replay on one non-primary result from the local server"
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be success
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole\ncommon\nmongosh --version\n15s mongosh'
      The contents of file "$fixture/args" should equal '--host|127.0.0.1|--port|27017|--quiet|--eval'
      The contents of file "$fixture/query" should include 'db.adminCommand({ isMaster: 1 })'
      The contents of file "$fixture/query" should include 'r && r.ok === 1 && r.ismaster === false ? "non-primary" : "unsafe"'
      The contents of file "$fixture/query" should include '__KB_LEAVE_ISMASTER__'
      The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
    End

    It "uses mongo SSL flags on 4.0 and falls back to KB_SERVICE_PORT"
      export MONGOSH_RC=1 TLS_ENABLED=true MONGODB_SERVICE_VERSION=4.0.28 KB_SERVICE_PORT=27018
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be success
      The contents of file "$PROBES" should equal $'5s syncerctl\ngetrole\ncommon\nmongosh --version\n15s mongo'
      The contents of file "$fixture/args" should equal '--host|127.0.0.1|--port|27018|--ssl|--sslAllowInvalidCertificates|--sslAllowInvalidHostnames|--quiet|--eval'
      The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
    End

    It "uses mongosh TLS flags on 6.0, prefers SERVICE_PORT and tolerates diagnostics"
      export TLS_ENABLED=true MONGODB_SERVICE_VERSION=6.0 SERVICE_PORT=27019 KB_SERVICE_PORT=27018
      export CLIENT_OUTPUT='warning\n__KB_LEAVE_ISMASTER__non-primary\nmore diagnostics'
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be success
      The stderr should include "warning"
      The contents of file "$PROBES" should include '15s mongosh'
      The contents of file "$fixture/args" should equal '--host|127.0.0.1|--port|27019|--tls|--tlsAllowInvalidCertificates|--tlsAllowInvalidHostnames|--quiet|--eval'
      The contents of file "$LEAVES" should equal 'leave --instance mongodb-2'
    End

    Context "invalid probe result"
      Parameters
        unsafe     '__KB_LEAVE_ISMASTER__unsafe'
        empty      ''
        unmarked   'non-primary'
        duplicate  '__KB_LEAVE_ISMASTER__non-primary\n__KB_LEAVE_ISMASTER__non-primary'
        mixed      '__KB_LEAVE_ISMASTER__unsafe\n__KB_LEAVE_ISMASTER__non-primary'
        malformed  '__KB_LEAVE_ISMASTER__non-primary-extra'
        ambiguous  '__KB_LEAVE_ISMASTER__non-primary\n__KB_LEAVE_ISMASTER__other'
      End
      It "rejects $1 isMaster output"
        export CLIENT_OUTPUT="$2"
        When run bash ../scripts/mongodb-member-leave.sh
        The status should be failure
        The stderr should include "isMaster"
        The contents of file "$PROBES" should include '15s mongosh'
        The contents of file "$LEAVES" should equal ''
      End
    End

    It "ignores a non-primary marker written only to stderr"
      export CLIENT_OUTPUT='' CLIENT_STDERR='__KB_LEAVE_ISMASTER__non-primary'
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be failure
      The stderr should include "$CLIENT_STDERR"
      The stderr should include "isMaster"
      The contents of file "$LEAVES" should equal ''
    End

    Context "failed client"
      Parameters:value 'connection failed' '__KB_LEAVE_ISMASTER__non-primary'
      It "blocks leave even with stdout '$1'"
        export CLIENT_RC=19 CLIENT_OUTPUT="$1"
        When run bash ../scripts/mongodb-member-leave.sh
        The status should be failure
        The stderr should include "isMaster failed with exit code 19"
        The stderr should include "$1"
        The contents of file "$LEAVES" should equal ''
      End
    End

    It "rejects an isMaster timeout"
      export TIMEOUT_AT=15s
      When run bash ../scripts/mongodb-member-leave.sh
      The status should be failure
      The stderr should include "isMaster failed with exit code 124"
      The contents of file "$PROBES" should include '15s mongosh'
      The contents of file "$LEAVES" should equal ''
    End
  End
End
