# shellcheck shell=bash
# Empty strings in ShellSpec Parameters are test inputs.
# shellcheck disable=SC2286

Describe 'ORC member leave'
  setup() {
    fixture=$(mktemp -d)
    export CALLS="$fixture/calls" PATH="$fixture:$PATH"
    export KB_AGENT_POD_NAME=mysql-0 KB_LEAVE_MEMBER_POD_NAME=mysql-1
    export RESPONSE='[]' QUERY_RC=0 FORGET_RC=0
    : > "$CALLS"
    sed 's|/kubeblocks/orchestrator-client|client|g' ../scripts/orc-member-leave.sh > "$fixture/action"
    printf '#!/bin/sh\nexit 0\n' > "$fixture/sleep"
    cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
echo "$*" >> "$CALLS"
case "$2" in
  forget) exit "$FORGET_RC" ;;
  clusters) echo business ;;
  instance|api)
    if (( QUERY_RC != 0 )); then echo 'query failed' >&2; fi
    if [[ "$2" == api ]]; then printf '%s' "$RESPONSE"; fi
    exit "$QUERY_RC" ;;
  *) exit 99 ;;
esac
CLIENT
    chmod +x "$fixture/client" "$fixture/sleep"
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  It 'forgets and verifies the leaving pod when invoked on another pod'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Instance mysql-1 successfully removed'
    The contents of file "$CALLS" should equal $'-c forget -i mysql-1\n-c api -path search?s=mysql-1'
  End

  It 'uses the execution pod on older runtimes without the contract variable'
    unset KB_LEAVE_MEMBER_POD_NAME
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Instance mysql-0 successfully removed'
    The contents of file "$CALLS" should equal $'-c forget -i mysql-0\n-c api -path search?s=mysql-0'
  End

  Describe 'empty target'
    Parameters
      ''
      '  '
    End
    It 'rejects an explicitly blank leaving pod before calling Orchestrator'
      KB_LEAVE_MEMBER_POD_NAME=$1
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'member'
      The contents of file "$CALLS" should be blank
    End
  End

  It 'rejects a missing target when neither identity is available'
    unset KB_LEAVE_MEMBER_POD_NAME KB_AGENT_POD_NAME
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'member'
    The contents of file "$CALLS" should be blank
  End

  Describe 'failed query'
    Parameters
      ''
      '[]'
      '{"Code":"ERROR"}'
    End
    It 'fails when the final query fails even if the reachability check would pass'
      RESPONSE=$1 QUERY_RC=7
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'query failed'
      The stdout should not include 'successfully removed'
    End
  End

  Describe 'invalid search response'
    Parameters
      ''
      'null'
      '{"Code":"ERROR"}'
      '[] []'
      '[false]'
      '[{"Key":{}}]'
      '[{"Key":{"Hostname":""}}]'
      'invalid JSON'
    End
    It 'rejects unverifiable search responses'
      RESPONSE=$1
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'response'
      The stdout should not include 'successfully removed'
    End
  End

  Describe 'present member'
    Parameters
      'mysql-1'
      'mysql-1.mysql-headless.example.svc'
    End
    It 'reports the target still present by short name or FQDN'
      RESPONSE='[{"Key":{"Hostname":"'"$1"'"}}]'
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'mysql-1 still exists'
      The stdout should not include 'successfully removed'
    End
  End

  It 'succeeds on retry when only a similarly named member exists'
    FORGET_RC=1 RESPONSE='[{"Key":{"Hostname":"mysql-10.mysql-headless"}}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Instance mysql-1 successfully removed'
  End

  It 'URL-encodes the search argument'
    KB_LEAVE_MEMBER_POD_NAME='name&query'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should include 'search?s=name%26query'
  End
End
