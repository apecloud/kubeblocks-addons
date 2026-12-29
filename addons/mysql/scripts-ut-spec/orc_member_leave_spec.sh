# shellcheck shell=bash
# Empty strings in ShellSpec Parameters are test inputs.
# shellcheck disable=SC2286

Describe 'ORC member leave'
  setup() {
    fixture=$(mktemp -d)
    export CALLS="$fixture/calls" PATH="$fixture:$PATH"
    export KB_AGENT_POD_NAME=mysql-0 KB_LEAVE_MEMBER_POD_NAME=mysql-1
    export CLUSTER_COMPONENT_NAME=mysql CLUSTER_NAMESPACE=dev
    export BEFORE='[{"Key":{"Hostname":"mysql-1.mysql-headless","Port":3307}}]'
    export RESPONSE='[]' BEFORE_RC=0 QUERY_RC=0 FORGET_RC=0
    : > "$CALLS"
    sed 's|/orc-scripts/orchestrator-client|client|g' ../scripts/orc-member-leave.sh > "$fixture/action"
    printf '#!/bin/sh\nexit 0\n' > "$fixture/sleep"
    cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
echo "$*" >> "$CALLS"
case "$2" in
  forget) touch "$CALLS.written"; exit "$FORGET_RC" ;;
  api)
    if [[ ! -e "$CALLS.written" ]]; then printf '%s' "$BEFORE"; exit "$BEFORE_RC"; fi
    if (( QUERY_RC != 0 )); then echo 'query failed' >&2; fi
    printf '%s' "$RESPONSE"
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
    The contents of file "$CALLS" should equal $'-c api -path search?s=mysql-1\n-c forget -i mysql-1.mysql-headless:3307\n-c api -path search?s=mysql-1'
  End

  Describe 'shared Orchestrator'
    Parameters
      'mysql-1.mysql-headless.prod.svc.cluster.local'
      'mysql-1.other-headless.dev.svc.cluster.local'
    End
    It 'does not forget the same pod name in another namespace or component'
      BEFORE='[{"Key":{"Hostname":"'"$1"'","Port":3306}},{"Key":{"Hostname":"mysql-10.mysql-headless.prod.svc.cluster.local","Port":3306}}]'
      When run bash "$fixture/action"
      The status should be success
      The stdout should include 'successfully removed'
      The contents of file "$CALLS" should equal '-c api -path search?s=mysql-1'
    End
  End

  It 'forgets only the local FQDN and accepts the foreign member on readback'
    BEFORE='[{"Key":{"Hostname":"mysql-1.mysql-headless.prod.svc.cluster.local","Port":3306}},
             {"Key":{"Hostname":"mysql-1.mysql-headless.dev.svc.cluster.local","Port":3307}}]'
    RESPONSE='[{"Key":{"Hostname":"mysql-1.mysql-headless.prod.svc.cluster.local","Port":3306}}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path search?s=mysql-1\n-c forget -i mysql-1.mysql-headless.dev.svc.cluster.local:3307\n-c api -path search?s=mysql-1'
  End

  It 'uses the execution pod on older runtimes without the contract variable'
    unset KB_LEAVE_MEMBER_POD_NAME
    BEFORE='[{"Key":{"Hostname":"mysql-0","Port":3306}}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Instance mysql-0 successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path search?s=mysql-0\n-c forget -i mysql-0:3306\n-c api -path search?s=mysql-0'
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

  It 'does not forget when the initial search fails despite a valid response body'
    export BEFORE_RC=7
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'rc=7'
    The contents of file "$CALLS" should equal '-c api -path search?s=mysql-1'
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
      '[{"Key":{"Hostname":"   "}}]'
      '[{"Key":{"Hostname":" mysql-1","Port":3306}}]'
      '[{"Key":{"Hostname":"mysql-1 ","Port":3306}}]'
      '[{"Key":{"Hostname":"mysql\t-1","Port":3306}}]'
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
      'mysql-1.mysql-headless.dev.svc'
    End
    It 'reports the target still present by short name or FQDN'
      RESPONSE='[{"Key":{"Hostname":"'"$1"'","Port":3307}}]'
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'mysql-1 still exists'
      The stdout should not include 'successfully removed'
    End
  End

  Describe 'invalid initial lookup'
    Parameters
      '[{"Key":{"Hostname":"   ","Port":3306}}]'
      '[{"Key":{"Hostname":"mysql-1","Port":3306}},{"Key":{"Hostname":"mysql-1.mysql-headless","Port":3307}}]'
      '[{"Key":{"Hostname":"mysql-1"}}]'
      '[{"Key":{"Hostname":"mysql-1","Port":"3306"}}]'
      '[{"Key":{"Hostname":"mysql-1","Port":0}}]'
      '[{"Key":{"Hostname":"mysql-1","Port":3306.5}}]'
      '[{"Key":{"Hostname":"mysql-1","Port":65536}}]'
    End
    It 'fails without issuing forget'
      BEFORE=$1
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'response'
      The contents of file "$CALLS" should equal '-c api -path search?s=mysql-1'
    End
  End

  It 'accepts a lost forget response only after verifying absence'
    FORGET_RC=1 RESPONSE='[{"Key":{"Hostname":"mysql-10.mysql-headless","Port":3307}}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'Instance mysql-1 successfully removed'
    The contents of file "$CALLS" should include '-c forget -i mysql-1.mysql-headless:3307'
  End

  retry_leave() {
    bash "$fixture/action" > "$fixture/first" 2>&1 && return 2
    bash "$fixture/action"
  }

  It 'does not forget mysql-10 on retry after the first verification failed'
    export MEMBERS="$fixture/members"
    printf '%s\n' mysql-0:3306 mysql-1:3306 mysql-10:3306 > "$MEMBERS"
    cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
if [[ $2 == forget ]]; then
  key=$4
  [[ $key == *:* ]] || key+=:3306
  echo "$key" >> "$CALLS"
  # Orchestrator v3.2.6 resolves a unique substring on the same port.
  matches=$(awk -F: -v key="$key" 'BEGIN {split(key,k,":")} index($1,k[1]) && $2==k[2]' "$MEMBERS")
  [[ -n $matches && $matches != *$'\n'* ]] && key=$matches
  grep -Fxv "$key" "$MEMBERS" > "$MEMBERS.new"
  mv "$MEMBERS.new" "$MEMBERS"
elif [[ -s $CALLS && ! -e $CALLS.failed ]]; then
  touch "$CALLS.failed"
  exit 7
else
  jq -Rn '[inputs | split(":") | {Key:{Hostname:.[0],Port:(.[1]|tonumber)}}]' < "$MEMBERS"
fi
CLIENT
    When run retry_leave
    The status should be success
    The contents of file "$fixture/first" should include 'rc=7'
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal 'mysql-1:3306'
    The contents of file "$MEMBERS" should equal $'mysql-0:3306\nmysql-10:3306'
  End

  It 'URL-encodes the search argument'
    KB_LEAVE_MEMBER_POD_NAME='name&query'
    BEFORE='[]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal '-c api -path search?s=name%26query'
  End

  Describe 'chart client retry policy'
    stub_curl() {
      export ORCHESTRATOR_API=http://orc:3000
      export FAULT= BEFORE_STATUS=200 AFTER_STATUS=200
      unset ORC_CLIENT_REQUEST_TIMEOUT
      ln -s "$(command -v sed)" "$fixture/gsed"
      cp ../scripts/orchestrator-client.sh "$fixture/current"
      sed -e 's|/orc-scripts/orchestrator-client|current|g' \
          -e 's|/scripts/orchestrator-client|legacy|g' ../scripts/orc-member-leave.sh > "$fixture/action"
      cat > "$fixture/legacy" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS.legacy"
current "$@" || current "$@"
SH
      : > "$CALLS.legacy"
      cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ $* == *--head* ]] && exit 0
echo "${!#}" >> "$CALLS"
status=200
case "${!#}" in
  */forget/*)
    touch "$CALLS.written"
    case "$FAULT" in
      disconnect) exit 52 ;;
      malformed) echo 'invalid JSON' ;;
      unavailable) status=503; echo '[]' ;;
      rejected) status=500; echo '{"Code":"ERROR","Message":"forget rejected"}' ;;
      *) echo '{"Code":"OK"}' ;;
    esac ;;
  */search*)
    if [[ $FAULT == retry && $(wc -l < "$CALLS") -eq 1 ]]; then exit 52; fi
    if [[ -e "$CALLS.written" ]]; then
      status=$AFTER_STATUS; printf '%s' "$RESPONSE"
    else
      status=$BEFORE_STATUS; printf '%s' "$BEFORE"
    fi ;;
esac
if [[ $* == *' -w '* ]]; then printf '\n%s' "$status"; fi
CURL
      chmod +x "$fixture/curl" "$fixture/current" "$fixture/legacy"
    }
    BeforeEach 'stub_curl'

    It 'still retries a failed search'
      FAULT=retry BEFORE='[]'
      When run bash ../scripts/orchestrator-client.sh -c api -path 'search?s=mysql-1'
      The status should be success
      The stdout should equal '[]'
      The contents of file "$CALLS" should equal $'http://orc:3000/api/search?s=mysql-1\nhttp://orc:3000/api/search?s=mysql-1'
    End

    It 'uses the client on the action volume even when the other volume still retries writes'
      FAULT=disconnect
      When run bash "$fixture/action"
      The status should be success
      The stdout should include 'successfully removed'
      The contents of file "$CALLS.legacy" should be blank
      The contents of file "$CALLS" should equal $'http://orc:3000/api/search?s=mysql-1\nhttp://orc:3000/api/forget/mysql-1.mysql-headless/3307\nhttp://orc:3000/api/search?s=mysql-1'
    End

    Describe 'HTTP search failures'
      Parameters
        503 '[]'
        302 '[{"Key":{"Hostname":"mysql-10","Port":3306}}]'
      End
      It "rejects HTTP $1 before forget"
        BEFORE_STATUS=$1 BEFORE=$2
        When run bash "$fixture/action"
        The status should equal 1
        The stderr should include 'Could not search'
        The stdout should not include 'successfully removed'
        The contents of file "$CALLS" should equal 'http://orc:3000/api/search?s=mysql-1'
      End
      It "rejects HTTP $1 during verification"
        AFTER_STATUS=$1 RESPONSE=$2
        When run bash "$fixture/action"
        The status should equal 1
        The stderr should include 'Could not search'
        The stdout should not include 'successfully removed'
        The contents of file "$CALLS" should equal $'http://orc:3000/api/search?s=mysql-1\nhttp://orc:3000/api/forget/mysql-1.mysql-headless/3307\nhttp://orc:3000/api/search?s=mysql-1'
      End
    End

    It 'preserves the raw business error on HTTP 500'
      FAULT=rejected
      When run current -c api -path forget/mysql-1/3307
      The status should equal 1
      The stdout should include 'forget rejected'
      The contents of file "$CALLS" should equal 'http://orc:3000/api/forget/mysql-1/3307'
    End

    It 'treats an unconfirmed HTTP error as unknown with a deadline'
      export ORC_CLIENT_REQUEST_TIMEOUT=7
      FAULT=unavailable
      When run current -c forget -i mysql-1:3307
      The status should equal 75
      The contents of file "$CALLS" should equal 'http://orc:3000/api/forget/mysql-1/3307'
    End

    Describe 'HTTP 500 with an explicit rejection'
      Parameters
        ''
        7
      End
      It 'reports the business error with timeout "$1"'
        export ORC_CLIENT_REQUEST_TIMEOUT=$1
        FAULT=rejected
        When run current -c forget -i mysql-1:3307
        The status should equal 1
        The stderr should include 'forget rejected'
        The contents of file "$CALLS" should equal 'http://orc:3000/api/forget/mysql-1/3307'
      End
    End

    Parameters
      'disconnect'
      'malformed'
      'unavailable'
    End
    It 'never replays a forget with an ambiguous response'
      export FAULT=$1
      When run bash ../scripts/orchestrator-client.sh -c forget -i mysql-1:3307
      The status should be failure
      The stderr should include 'Cannot access orchestrator'
      The contents of file "$CALLS" should equal 'http://orc:3000/api/forget/mysql-1/3307'
    End
  End
End
