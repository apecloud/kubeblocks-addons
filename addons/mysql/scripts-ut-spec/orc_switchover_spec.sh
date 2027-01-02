# shellcheck shell=bash

Describe "MySQL ORC switchover"
  setup_orc() {
    fixture=$(mktemp -d)
    export fixture PATH="$fixture:$PATH" ORCHESTRATOR_API=http://test/api
    export TEST_BASH="$BASH"
    export KB_SWITCHOVER_ROLE=primary KB_SWITCHOVER_CURRENT_NAME=mysql-0
    export KB_SWITCHOVER_CANDIDATE_NAME=mysql-1 CLUSTER_NAME=business
    export MYSQL_ROOT_USER=root MYSQL_ROOT_PASSWORD=switchoverCanary
    unset MYSQL_PWD
    unset ORC_CLIENT_REQUEST_TIMEOUT ORC_SWITCHOVER_BUDGET_SECONDS
    unset ORC_CLIENT_EXPECTED_CLUSTER MYSQL_POD_FQDN_LIST
    unset ORCHESTRATOR_AUTH_USER ORCHESTRATOR_AUTH_PASSWORD ORCHESTRATOR_AUTH_USER_HEADER
    ln -s "$(command -v sed)" "$fixture/gsed"
    echo 0 > "$fixture/clock"
    : > "$fixture/calls"
    : > "$fixture/http"
    : > "$fixture/sleeps"
    : > "$fixture/mysql-args"
    : > "$fixture/sql"
    # Every subshell and client process reads the same simulated clock.
    for script in orc-switchover orchestrator-client; do
      # Expand fixture and read the clock when the copy runs.
      # shellcheck disable=SC2016
      sed -E -e 's/([^[:alnum:]_])[$]?SECONDS/\1$(<"$fixture\/clock")/g' \
        -e 's|/orc-scripts/orchestrator-client|"$fixture/client"|g' \
        "../scripts/$script.sh" > "$fixture/$script"
    done
    export topology='[
      {"Key":{"Hostname":"mysql-0","Port":3306},"MasterKey":{"Hostname":"mysql-1"},
       "ReadOnly":true,"ReplicationIOThreadRuning":true,"ReplicationSQLThreadRuning":true,
       "IsLastCheckValid":true,"IsRecentlyChecked":true},
      {"Key":{"Hostname":"mysql-1","Port":3306},"MasterKey":{"Hostname":""},
       "ReadOnly":false,"IsCoMaster":false,"IsLastCheckValid":true,"IsRecentlyChecked":true}
    ]'
    cat > "$fixture/date" <<'SH'
#!/bin/bash
printf '2026-12-20T22:57:%02d+08:00\n' "$(<"$fixture/clock")"
SH
    cat > "$fixture/sleep" <<'SH'
#!/bin/bash
echo "$1" >> "$fixture/sleeps"
[[ $1 == *.* ]] || echo "$(( $(<"$fixture/clock") + $1 ))" > "$fixture/clock"
SH
    cat > "$fixture/client" <<'SH'
#!/bin/bash
now=$(<"$fixture/clock")
echo "$now $ORC_CLIENT_REQUEST_TIMEOUT $*" >> "$fixture/calls"
if [[ -n $use_curl ]]; then
  if [[ $latency == takeover_head_timeout && $2 == graceful-master-takeover-auto ]]; then
    export latency=head_timeout
  fi
  exec "$TEST_BASH" "$fixture/orchestrator-client" "$@"
fi
case "$*" in
  '-c which-cluster-master -i mysql-0')
    [[ $retry == yes && $now == 0 ]] && exit 75
    echo "probe diagnostic" >&2
    echo "${master-mysql-0:3306}"
    exit "${master_rc:-0}" ;;
  '-c which-cluster-master -i '*)
    echo "$((now + ${peer_seconds:-0}))" > "$fixture/clock"
    case "$4" in
      mysql-2) exit 75 ;;
      mysql-3) echo mysql-0:3306 ;;
      *) echo "${peer_master-mysql-0:3306}" ;;
    esac ;;
  '-c graceful-master-takeover-auto -i mysql-0'|'-c graceful-master-takeover-auto -i mysql-0 -d mysql-1')
    [[ $takeover_rc == 1 ]] && echo 'invalid connection' >&2
    exit "${takeover_rc:-0}" ;;
  '-c discover -i mysql-0')
    grep -qx START "$fixture/executed" && rm -f "$fixture/broken"
    exit "${discover_rc:-0}" ;;
  '-c api -path cluster/instance/mysql-0/3306')
    [[ $retry == yes && $now == 1 ]] && exit 75
    if [[ -f $fixture/broken ]]; then cat "$fixture/broken"; else echo "$topology"; fi ;;
  '-c set-cluster-alias -i mysql-0 -alias business')
    [[ -n $alias_rc ]] && exit "$alias_rc"
    echo REPAIRED ;;
  *) exit 99 ;;
esac
SH
    cat > "$fixture/mysql" <<'SH'
#!/bin/bash
echo "${MYSQL_PWD+set} $*" >> "$fixture/mysql-args"
[[ $MYSQL_PWD == "$MYSQL_ROOT_PASSWORD" ]] || exit 98
if [[ $* == *'SELECT @@global.read_only, @@global.version;' ]]; then
  echo "$(( $(<"$fixture/clock") + ${read_seconds:-0} ))" > "$fixture/clock"
  printf '%s\t%s\n' "${read_only-1}" "${version-8.0.46}"
  [[ $read_rc != 1 ]] || { echo "read failed: $MYSQL_PWD" >&2; exit 1; }
  exit 0
fi
# Keep the entire redacted batch separate from what the client executes.
sql=$(cat)
printf '%s\n' "${sql//"$MYSQL_ROOT_PASSWORD"/REDACTED}" >> "$fixture/sql"
while IFS= read -r -d ';' statement; do
  case "$statement" in
    *'STOP SLAVE'*) echo STOP ;;
    *'CHANGE MASTER TO'*)
      echo CHANGE
      if [[ $change_error == yes && " $* " != *' --force '* && " $* " != *' -f '* ]]; then
        echo "syntax error near $MYSQL_PWD" >&2
        exit 1
      fi ;;
    *'START SLAVE'*) echo START ;;
  esac
done <<< "$sql" >> "$fixture/executed"
SH
    cat > "$fixture/curl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$fixture/args"
{ printf '<%s>' "$@"; echo; } >> "$fixture/argv"
url=${!#}
case "$url" in
  --help) echo "curl options"; exit 0 ;;
  --version)
    [[ $response == old_curl ]] && exit 2
    [[ $response == probe_expired ]] && exit 75
    exit 0 ;;
esac
path=${url#*/api/}
limit=none
while (( $# )); do
  case "$1" in
    -m) shift; limit=$1 ;;
    -w) shift; write_out=$1 ;;
    --head) path=HEAD ;;
    -f|--fail) exit 22 ;;
  esac
  shift
done
now=$(<"$fixture/clock")
echo "$now $limit $path" >> "$fixture/http"
case "$latency" in
  full) cost=$limit ;;
  slow_lookup) cost=0; [[ $path == cluster-info/* ]] && cost=$limit ;;
  discovery) cost=1 ;;
  head_timeout)
    if [[ $url == http://a/api || $url == http://a/api/leader-check ]]; then
      echo "$((now + limit))" > "$fixture/clock"
      exit 28
    fi
    cost=0 ;;
  slow)
    case "$path" in
      HEAD|cluster-info/*) cost=1 ;;
      *) cost=$limit ;;
    esac ;;
  *) cost=0 ;;
esac
echo "$((now + cost))" > "$fixture/clock"
case "$path" in
  HEAD)
    case "$response" in
      unauthorized) echo 'HTTP/1.1 401 Unauthorized' ;;
      unreachable) exit 7 ;;
      head_expired) exit 75 ;;
    esac ;;
  leader-check|routed-leader-check)
    case "$response:$url" in
      leader_timeout:http://a/api/leader-check) echo 200; exit 28 ;;
      leader_expired:*) exit 75 ;;
      routed:http://b/api/routed-leader-check) echo 200 ;;
      routed:*|fallback:*) echo 503 ;;
      *) echo 200 ;;
    esac ;;
  master/mysql-0)
    if [[ $response == bad_master ]]; then echo '[]'; else echo '{"ClusterName":"mysql-0:3306"}'; fi ;;
  cluster/mysql-0)
    if [[ $response == bad_instances ]]; then echo null; else echo "$topology"; fi ;;
  cluster/instance/mysql-0/3306)
    if [[ $response == new_primary && -f $fixture/lookup ]]; then
      echo "${topology//mysql-1/mysql-2}"
    else
      echo "$topology"
    fi ;;
  graceful-master-takeover-auto/mysql-0*)
    case "$response" in
      timeout) exit 28 ;;
      no_replicas) echo "{\"Code\":\"ERROR\",\"Message\":\"Master doesn't seem to have replicas\"}" ;;
      error) echo '{"Code":"ERROR","Message":"takeover refused"}' ;;
      invalid) echo 'not json' ;;
      empty) : ;;
      object) echo '{}' ;;
      missing) echo '{"Code":"OK","Details":{}}' ;;
      blank) echo '{"Code":"OK","Details":{"SuccessorKey":{"Hostname":""}}}' ;;
      bad_key) echo '{"Code":"OK","Details":{"SuccessorKey":[]}}' ;;
      bad_host) echo '{"Code":"OK","Details":{"SuccessorKey":{"Hostname":42,"Port":3306}}}' ;;
      unknown) echo '{"Code":"UNKNOWN","Details":{"SuccessorKey":{"Hostname":"mysql-1"}}}' ;;
      *) echo '{"Code":"OK","Details":{"SuccessorKey":{"Hostname":"mysql-1","Port":3306}}}' ;;
    esac ;;
  cluster-info/mysql-0)
    case "$response" in
      bad_lookup) echo '[]' ;;
      stale_lookup) echo '{"ClusterName":"mysql-0:3306"}' ;;
      stale_once)
        if [[ -f $fixture/lookup ]]; then echo '{"ClusterName":"mysql-1:3306"}'
        else echo '{"ClusterName":"mysql-0:3306"}'; fi ;;
      new_primary) echo '{"ClusterName":"mysql-2:3306"}' ;;
      *) echo '{"ClusterName":"mysql-1:3306"}' ;;
    esac
    : > "$fixture/lookup" ;;
  'set-cluster-alias/mysql-'[012]'%3A3306?alias=business')
    case "$response" in
      bad_alias) echo '[]' ;;
      alias_error) echo '{"Code":"ERROR","Message":"alias refused"}' ;;
      *) echo '{"Code":"OK"}' ;;
    esac ;;
  *) exit 99 ;;
esac
if [[ $write_out == '\n%{http_code}' ]]; then printf '\n200'; fi
SH
    chmod +x "$fixture/client" "$fixture/curl" "$fixture/date" "$fixture/sleep" "$fixture/mysql" "$fixture/orchestrator-client"
  }
  cleanup_orc() {
    rm -rf "$fixture"
  }
  BeforeEach 'setup_orc'
  AfterEach 'cleanup_orc'

  switchover() {
    "$BASH" "$fixture/orc-switchover"
  }

  takeover() {
    "$BASH" "$fixture/orchestrator-client" -c graceful-master-takeover-auto -i mysql-0 -d mysql-1
  }

  It "confirms an acknowledged takeover before writing the alias"
    When call switchover
    The status should equal 0
    The stdout should include REPAIRED
    The stderr should include "rc=0"
    The contents of file "$fixture/mysql-args" should be blank
    The contents of file "$fixture/calls" should equal "0 3 -c which-cluster-master -i mysql-0
0 46 -c graceful-master-takeover-auto -i mysql-0 -d mysql-1
0 3 -c api -path cluster/instance/mysql-0/3306
0 4 -c set-cluster-alias -i mysql-0 -alias business"
  End

  Describe "healthy replica sets"
    Parameters
      1 ""
      2 ""
      2 mysql-1
    End
    It "keeps healthy takeover with $1 replicas and candidate '$2' free of local SQL"
      KB_SWITCHOVER_CANDIDATE_NAME=$2
      if [[ $1 == 2 ]]; then
        topology=$(jq -c '. + [.[0] | .Key.Hostname="mysql-2"]' <<< "$topology")
      fi
      When call switchover
      The status should equal 0
      The stdout should include REPAIRED
      The stderr should include "rc=0"
      The contents of file "$fixture/mysql-args" should be blank
    End
  End

  It "retries a transient precheck and a failed topology read without repeating takeover"
    export retry=yes takeover_rc=75
    When call switchover
    The status should equal 0
    The stdout should include REPAIRED
    The stderr should include "rc=75"
    The contents of file "$fixture/mysql-args" should be blank
    The contents of file "$fixture/calls" should include "1 45 -c graceful-master-takeover-auto"
    The contents of file "$fixture/calls" should include "3 3 -c api -path cluster/instance/mysql-0/3306"
    The value "$(grep -c graceful-master "$fixture/calls")" should equal 1
  End

  It "infers the successor from the old primary when no candidate was specified"
    export KB_SWITCHOVER_CANDIDATE_NAME="" takeover_rc=75
    When call switchover
    The status should equal 0
    The stderr should include "rc=75"
    The stdout should include REPAIRED
    The contents of file "$fixture/calls" should not include " -d "
    The contents of file "$fixture/calls" should include "cluster/instance/mysql-0/3306"
  End

  Describe "unsafe or stale topology"
    Parameters
      0  '.[0].ClusterName="mysql-0:3306"'
      0  '.[1].ClusterName="mysql-0:3306"'
      0  '.[1].Key.Port=false'
      0  '.[1].Key.Port=0'
      0  '.[1].Key.Port=3306.5'
      0  '.[0].ReadOnly=false'
      0  '.[1].ReadOnly=true'
      75 '.[1].ReadOnly=true'
      75 '.[0].ReplicationIOThreadRuning=false'
      75 '.[0].ReplicationSQLThreadRuning=false'
      0  '.[1].MasterKey.Hostname="mysql-0"'
      75 '.[1].MasterKey.Hostname="mysql-0"'
      0  '.[1].MasterKey.Hostname="mysql-2" | . + [{"Key":{"Hostname":"mysql-2"}}]'
      0  '.[1].IsCoMaster=true'
      75 '.[1].IsCoMaster=true'
      0  '.[0].IsLastCheckValid=false'
      75 '.[0].IsRecentlyChecked=false'
      75 '.[1].IsLastCheckValid=false'
      0  '.[1].IsRecentlyChecked=false'
      0  'del(.[1])'
      75 '.[0].MasterKey.Hostname="other" | .[1].Key.Hostname="other"'
      75 '.[0].MasterKey.Hostname="mysql-0"' auto
    End
    It "polls through the last eligible round for rc=$1 and $2"
      export takeover_rc="$1" ORC_SWITCHOVER_BUDGET_SECONDS=13
      [[ ${3:-} != auto ]] || KB_SWITCHOVER_CANDIDATE_NAME=""
      topology=$(jq -c "$2" <<< "$topology")
      When call switchover
      The status should equal 1
      The stdout should not include REPAIRED
      The stderr should include "ERROR[unconfirmed]"
      The value "$(grep 'api -path cluster/instance/mysql-0/3306' "$fixture/calls" | cut -d' ' -f1,2)" should equal "0 3
2 3
4 3
6 3
8 1"
      The contents of file "$fixture/clock" should equal 8
      The contents of file "$fixture/calls" should not include set-cluster-alias
      The contents of file "$fixture/mysql-args" should be blank
    End
  End

  Describe "upstream missing from the snapshot"
    Parameters
      short mysql-2 1
      short mysql-2.mysql-headless.default.svc.cluster.local 1
      fqdn mysql-2 1
      fqdn mysql-2.mysql-headless 1
      spaced mysql-2.mysql-headless. 1
      short outside 0
      short mysql-20 0
      short //mysql-2 0
      fqdn mysql-2.other-headless.ns2.svc.cluster.local 0
    End
    It "checks '$2' against the $1 pod list"
      export ORC_SWITCHOVER_BUDGET_SECONDS=13
      case "$1" in
        short) export MYSQL_POD_FQDN_LIST=mysql-0,mysql-1,mysql-2 ;;
        fqdn) export MYSQL_POD_FQDN_LIST=mysql-0.mysql-headless.default.svc.cluster.local,mysql-1.mysql-headless.default.svc.cluster.local,mysql-2.mysql-headless.default.svc.cluster.local ;;
        spaced) export MYSQL_POD_FQDN_LIST='mysql-0, mysql-1, mysql-2. , ' ;;
      esac
      topology=$(jq -c --arg name "$2" '.[1].MasterKey.Hostname=$name' <<< "$topology")
      When call switchover
      The status should equal "$3"
      if [[ $3 == 1 ]]; then
        The stderr should include "ERROR[unconfirmed]"
        The contents of file "$fixture/calls" should include "8 1 -c api -path cluster/instance/mysql-0/3306"
        The contents of file "$fixture/calls" should not include set-cluster-alias
      else
        The stderr should include "rc=0"
        The stdout should include REPAIRED
      fi
    End
  End

  Describe "detached or external upstream"
    Parameters
      '_'
      '//mysql-0'
      'outside'
    End
    It "accepts '$1' on the writable successor"
      topology=$(jq -c --arg name "$1" '.[1].MasterKey.Hostname=$name' <<< "$topology")
      When call switchover
      The status should equal 0
      The stderr should include "rc=0"
      The stdout should include REPAIRED
    End
  End

  It "stops on explicit failure without polling or persisting an alias"
    export takeover_rc=1
    When call switchover
    The status should equal 1
    The stdout should not include REPAIRED
    The stderr should include "ERROR[orc-explicit]"
    The contents of file "$fixture/calls" should not include "api -path"
    The contents of file "$fixture/calls" should not include set-cluster-alias
  End

  Describe "local reattachment"
    failed_tail() {
      export takeover_rc=1 peer_master=mysql-1:3306
      # The SQL thread is still running after error 1593.
      jq '.[0].ReplicationIOThreadRuning=false | .[0].LastIOError="Error 1593"' <<< "$topology" > "$fixture/broken"
    }
    BeforeEach 'failed_tail'

    Describe "failed takeover tails"
      Parameters
        detached 5.7.44 'MASTER_AUTO_POSITION=1'
        detached 8.0.45 'SOURCE_AUTO_POSITION=1, SOURCE_SSL=1'
        1593     5.7.44 'MASTER_AUTO_POSITION=1'
        1593     8.0.46 'SOURCE_AUTO_POSITION=1, SOURCE_SSL=1'
      End
      It "repairs a $1 old primary on $2 and verifies the refreshed topology"
        export version="$2"
        if [[ $1 == detached ]]; then
          jq '.[:1] | .[0].MasterKey.Hostname=""' <<< "$topology" > "$fixture/broken"
        fi
        When call switchover
        The status should equal 0
        The stdout should equal REPAIRED
        The stderr should include "rc=1"
        The stderr should not include "$MYSQL_ROOT_PASSWORD"
        The contents of file "$fixture/mysql-args" should equal "set --host=127.0.0.1 --port=3306 --user=root --connect-timeout=5 -Nse SELECT @@global.read_only, @@global.version;
set --host=127.0.0.1 --port=3306 --user=root --connect-timeout=5"
        The contents of file "$fixture/sql" should equal "STOP SLAVE;
CHANGE MASTER TO $3,
  MASTER_CONNECT_RETRY=1, MASTER_RETRY_COUNT=86400,
  MASTER_HOST='mysql-1', MASTER_PORT=3306,
  MASTER_USER='root', MASTER_PASSWORD='REDACTED';
START SLAVE;"
        The contents of file "$fixture/executed" should equal $'STOP\nCHANGE\nSTART'
        The contents of file "$fixture/calls" should equal "0 3 -c which-cluster-master -i mysql-0
0 46 -c graceful-master-takeover-auto -i mysql-0 -d mysql-1
0 3 -c which-cluster-master -i mysql-1
0 3 -c discover -i mysql-0
0 3 -c api -path cluster/instance/mysql-0/3306
0 4 -c set-cluster-alias -i mysql-0 -alias business"
      End
    End

    It "uses the first valid peer result after an unreachable peer and a stale one"
      export KB_SWITCHOVER_CANDIDATE_NAME="" read_only=ON peer_master=mysql-1:3307
      export MYSQL_POD_FQDN_LIST=' , mysql-0.headless. , , mysql-2.svc. , mysql-3. , mysql-4.ns.svc. , mysql-1 '
      topology=$(jq '.[1].Key.Port=3307' <<< "$topology")
      When call switchover
      The status should equal 0
      The stderr should include "rc=1"
      The stdout should equal REPAIRED
      The value "$(grep which-cluster-master "$fixture/calls" | cut -d' ' -f6)" should equal $'mysql-0\nmysql-2\nmysql-3\nmysql-4'
      The contents of file "$fixture/sql" should include "MASTER_HOST='mysql-1', MASTER_PORT=3307"
    End

    It "confirms a repaired retry even when the discover response is lost"
      export master=mysql-1:3306 discover_rc=75
      When call switchover
      The status should equal 0
      The stdout should equal REPAIRED
      The stderr should include "probe diagnostic"
      The contents of file "$fixture/calls" should equal "0 3 -c which-cluster-master -i mysql-0
0 3 -c api -path cluster/instance/mysql-0/3306
0 3 -c which-cluster-master -i mysql-1
0 3 -c discover -i mysql-0
0 3 -c api -path cluster/instance/mysql-0/3306
0 4 -c set-cluster-alias -i mysql-0 -alias business"
    End

    It "still requires a writable successor after successful local SQL"
      export ORC_SWITCHOVER_BUDGET_SECONDS=13
      topology=$(jq '.[1].ReadOnly=true' <<< "$topology")
      When call switchover
      The status should equal 1
      The stderr should include "ERROR[unconfirmed]"
      The contents of file "$fixture/executed" should equal $'STOP\nCHANGE\nSTART'
      The contents of file "$fixture/calls" should not include set-cluster-alias
    End

    Describe "candidate identity"
      Parameters
        self      mysql-0:3306
        mismatch  mysql-4:3306
        null      null
        empty     ""
        zero      mysql-1:0
        malformed mysql-1:bad
        multiline $'mysql-1:3306\nmysql-1:3306'
        trailing  $'mysql-1:3306\n'
      End
      It "rejects a $1 reply without trying other peers or connecting locally"
        export peer_master="$2" MYSQL_POD_FQDN_LIST=mysql-0,mysql-4,mysql-1
        When call switchover
        The status should equal 1
        The stderr should include "ERROR[orc-explicit]: takeover failed (rc=1) invalid connection"
        The value "$(grep which-cluster-master "$fixture/calls" | cut -d' ' -f6)" should equal $'mysql-0\nmysql-1'
        The contents of file "$fixture/mysql-args" should be blank
      End
    End

    Describe "local read-only check"
      Parameters
        MYSQL_ROOT_USER ""
        read_only 0
        read_only ""
        version ""
        read_rc 1
      End
      It "does not write locally when $1='$2'"
        export "$1=$2"
        When call switchover
        The status should equal 1
        The stderr should include "ERROR[orc-explicit]"
        The stdout should not include "$MYSQL_ROOT_PASSWORD"
        The stderr should not include "$MYSQL_ROOT_PASSWORD"
        The contents of file "$fixture/sql" should be blank
        The contents of file "$fixture/calls" should not include discover
      End
    End

    It "stops at a failed CHANGE and keeps the server diagnostic out of the action log"
      export change_error=yes
      When run "$BASH" -x "$fixture/orc-switchover"
      The status should equal 1
      The stderr should include "ERROR[orc-explicit]: takeover failed (rc=1)"
      The stderr should not include "$MYSQL_ROOT_PASSWORD"
      The stdout should not include "$MYSQL_ROOT_PASSWORD"
      The contents of file "$fixture/mysql-args" should not include "$MYSQL_ROOT_PASSWORD"
      The contents of file "$fixture/sql" should include "START SLAVE;"
      The contents of file "$fixture/executed" should equal $'STOP\nCHANGE'
      The contents of file "$fixture/calls" should not include discover
    End

    Describe "time exhausted before reattachment"
      Parameters
        peer_seconds 0
        read_seconds 1
      End
      It "stops before a local write when $1 consumes the remaining budget"
        export master=mysql-1:3306 ORC_SWITCHOVER_BUDGET_SECONDS=2 "$1=2"
        When call switchover
        The status should equal 1
        The stderr should include "ERROR[unconfirmed]"
        The contents of file "$fixture/calls" should include "0 2 -c api -path cluster/instance/mysql-0/3306"
        The contents of file "$fixture/calls" should include "0 2 -c which-cluster-master -i mysql-1"
        The value "$(grep -c -- --connect-timeout=2 "$fixture/mysql-args")" should equal "$2"
        The contents of file "$fixture/sql" should be blank
      End
    End

    It "recomputes connection and discovery limits and still requires confirmation"
      export master=mysql-1:3306 ORC_SWITCHOVER_BUDGET_SECONDS=4 peer_seconds=1 read_seconds=2
      When call switchover
      The status should equal 1
      The stderr should include "ERROR[unconfirmed]"
      The contents of file "$fixture/mysql-args" should include "--connect-timeout=3 -Nse"
      The contents of file "$fixture/mysql-args" should include "--connect-timeout=1"
      The contents of file "$fixture/calls" should include "3 1 -c discover -i mysql-0"
      The contents of file "$fixture/calls" should not include set-cluster-alias
    End
  End

  It "checks topology after an unexpected client exit without resending takeover"
    export takeover_rc=5
    When call switchover
    The status should equal 0
    The stderr should include "rc=5"
    The contents of file "$fixture/mysql-args" should be blank
    The stderr should not include "ERROR[orc-explicit]"
    The stdout should include REPAIRED
    The value "$(grep -c graceful-master "$fixture/calls")" should equal 1
    The contents of file "$fixture/calls" should include "api -path cluster/instance/mysql-0/3306"
  End

  Describe "malformed precheck API responses"
    Parameters
      bad_master which-cluster-master
      bad_instances which-cluster-instances
    End
    It "returns 75 when $2 cannot extract the requested fields"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT=3
      When run "$BASH" "$fixture/orchestrator-client" -c "$2" -i mysql-0
      The status should equal 75
      The stderr should not include "Cannot access orchestrator"
    End
  End

  It "retries failed master extraction within the eight-second cutoff"
    export response=bad_master use_curl=yes
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[precheck]"
    The value "$(cut -d' ' -f1,2 "$fixture/calls")" should equal "0 3
1 3
2 3
3 3
4 3
5 3
6 2
7 1"
    The contents of file "$fixture/calls" should not include graceful-master
    The contents of file "$fixture/calls" should not include set-cluster-alias
  End

  Describe "invalid precheck results"
    Parameters
      master null
      master '{}'
      master ""
      master 'mysql-0:notaport'
      master $'mysql-0:3306\nmysql-1:3306'
      master $'mysql-0:3306\n'
      master_rc 75
    End
    It "rejects $1='$2' and limits retries to the precheck budget"
      export "$1=$2"
      When call switchover
      The status should equal 1
      The stderr should include "ERROR[precheck]"
      The contents of file "$fixture/clock" should equal 7
      The contents of file "$fixture/calls" should include "7 1 -c which-cluster"
      The contents of file "$fixture/calls" should not include graceful-master
      The contents of file "$fixture/calls" should not include set-cluster-alias
    End
  End

  It "skips non-primary roles"
    KB_SWITCHOVER_ROLE=secondary
    When call switchover
    The status should equal 0
    The stdout should include skipping
    The contents of file "$fixture/calls" should be blank
  End

  It "clamps precheck to a shorter total budget"
    export ORC_SWITCHOVER_BUDGET_SECONDS=2 master_rc=75
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[precheck]"
    The contents of file "$fixture/calls" should equal "0 2 -c which-cluster-master -i mysql-0
1 1 -c which-cluster-master -i mysql-0"
    The contents of file "$fixture/clock" should equal 1
  End

  It "reports the explicit failure on a single node without inferring cluster size"
    export use_curl=yes response=no_replicas MYSQL_POD_FQDN_LIST=mysql-0
    topology='[{"Key":{"Hostname":"mysql-0","Port":3306}}]'
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[orc-explicit]"
    The stderr should include "seem to have replicas"
    The value "$(grep -c graceful-master "$fixture/http")" should equal 1
    The contents of file "$fixture/calls" should not include which-cluster-instances
    The contents of file "$fixture/calls" should not include "api -path"
    The contents of file "$fixture/calls" should not include set-cluster-alias
  End

  It "rejects a retry when mysql-0 follows mysql-2 instead of candidate mysql-1"
    export master=mysql-2:3306 ORC_SWITCHOVER_BUDGET_SECONDS=13
    topology=$(jq -c '.[0].MasterKey.Hostname = "mysql-2" | .[1].Key.Hostname = "mysql-2"' <<< "$topology")
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[unconfirmed]"
    The contents of file "$fixture/calls" should include "8 1 -c api -path cluster/instance/mysql-0/3306"
    The contents of file "$fixture/calls" should not include graceful-master
    The contents of file "$fixture/calls" should not include set-cluster-alias
  End

  It "confirms an already promoted candidate before repairing the alias"
    export master=mysql-1:3306
    When call switchover
    The status should equal 0
    The stdout should include REPAIRED
    The stderr should include "probe diagnostic"
    The contents of file "$fixture/mysql-args" should be blank
    The contents of file "$fixture/calls" should equal "0 3 -c which-cluster-master -i mysql-0
0 3 -c api -path cluster/instance/mysql-0/3306
0 4 -c set-cluster-alias -i mysql-0 -alias business"
  End

  It "stops before any request when the total budget is exhausted"
    export ORC_SWITCHOVER_BUDGET_SECONDS=0
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[precheck]"
    The contents of file "$fixture/calls" should be blank
  End

  It "does not confirm a takeover that had no time to start"
    export ORC_SWITCHOVER_BUDGET_SECONDS=9
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[unconfirmed]"
    The contents of file "$fixture/calls" should not include graceful-master
    The contents of file "$fixture/calls" should not include "api -path"
    The contents of file "$fixture/calls" should not include set-cluster-alias
  End

  It "retries alias writes until the deadline with at most four seconds per call"
    export master=mysql-1:3306 alias_rc=75 ORC_SWITCHOVER_BUDGET_SECONDS=15
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[alias]: failed to persist the cluster alias"
    The value "$(grep set-cluster-alias "$fixture/calls" | cut -d' ' -f1,2)" should equal "0 4
2 4
4 4
6 4
8 4
10 4
12 3
14 1"
    The contents of file "$fixture/clock" should equal 14
    The value "$(grep -c 'cluster/instance/' "$fixture/calls")" should equal 1
  End

  It "rechecks topology without writing an alias while cluster-info remains stale"
    export use_curl=yes response=stale_lookup ORC_SWITCHOVER_BUDGET_SECONDS=13
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[alias]"
    The contents of file "$fixture/http" should not include "set-cluster-alias/"
    The value "$(grep -c 'cluster/instance/mysql-0/3306' "$fixture/http")" should equal 7
    The value "$(grep -c 'cluster-info/mysql-0' "$fixture/http")" should equal 7
  End

  Describe "alias identity after a mismatch"
    Parameters
      stale_once mysql-1
      new_primary mysql-2
    End
    It "rechecks topology before writing only to $2 for $1"
      export use_curl=yes response="$1" ORC_SWITCHOVER_BUDGET_SECONDS=13
      [[ $1 != new_primary ]] || KB_SWITCHOVER_CANDIDATE_NAME=""
      When call switchover
      The status should equal 0
      The stderr should include "rc=0"
      The stdout should include '"OK"'
      The value "$(grep -E 'cluster/instance/|cluster-info/|set-cluster-alias/' "$fixture/http")" should equal "0 3 cluster/instance/mysql-0/3306
0 4 cluster-info/mysql-0
2 3 cluster/instance/mysql-0/3306
2 4 cluster-info/mysql-0
2 4 set-cluster-alias/$2%3A3306?alias=business"
    End
  End

  Describe "client alias identity"
    Parameters
      76 4
      1 ''
    End
    It "refuses a stale lookup with status $1 for timeout '$2'"
      export response=stale_lookup ORC_CLIENT_EXPECTED_CLUSTER=mysql-1:3306 ORC_CLIENT_REQUEST_TIMEOUT="$2"
      When run "$BASH" "$fixture/orchestrator-client" -c set-cluster-alias -i mysql-0 -alias business
      The status should equal "$1"
      The contents of file "$fixture/http" should not include "set-cluster-alias/"
      if [[ $1 == 76 ]]; then
        The stderr should be blank
      else
        The stderr should include "Cluster identity mismatch: expected mysql-1:3306, got mysql-0:3306"
      fi
    End
  End

  It "uses the lookup directly when no expected cluster is set"
    export response=stale_lookup
    When run "$BASH" "$fixture/orchestrator-client" -c set-cluster-alias -i mysql-0 -alias business
    The status should equal 0
    The stdout should include '"OK"'
    The contents of file "$fixture/http" should include "set-cluster-alias/mysql-0%3A3306?alias=business"
  End

  It "preserves the legacy curl arguments, retries and backoff without a timeout"
    export response=timeout
    When call takeover
    The status should equal 1
    The stderr should include "Cannot access orchestrator at http://test/api.  Check ORCHESTRATOR_API is configured correctly and orchestrator is running"
    The value "$(grep -Fxc -- '-s --head http://test/api' "$fixture/args")" should equal 1
    The value "$(grep -Fxc -- '-s -w \n%{http_code} http://test/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306' "$fixture/args")" should equal 8
    The contents of file "$fixture/sleeps" should equal $'0.1\n0.2\n0.5\n1\n2\n2.5\n5\n0'
  End

  It "keeps the legacy empty-response behavior when disabled"
    export response=empty
    When call takeover
    The status should equal 0
    The stdout should be blank
  End

  Describe "curl argument boundaries"
    auth_fixture() {
      export ORCHESTRATOR_AUTH_USER=fixture ORCHESTRATOR_AUTH_PASSWORD="two words"
      export ORCHESTRATOR_AUTH_USER_HEADER="X-Username: sample"
      ORCHESTRATOR_API="http://one/api http://two/api"
    }
    BeforeEach 'auth_fixture'

    Parameters
      supported '<--disallow-username-in-url>' '' '' ''
      supported '<--disallow-username-in-url>' 7 '<-m><7>' '<-m><2>'
      old_curl  '' '' '' ''
      old_curl  '' 7 '<-m><7>' '<-m><2>'
    End
    It "keeps spaced auth values intact for HEAD, discovery and takeover ($1, timeout=$3)"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT="$3"
      auth="<--basic><--user><fixture:two words>$2<-H><X-Username: sample>"
      When call takeover
      The status should equal 0
      The stdout should equal "mysql-1:3306"
      The contents of file "$fixture/argv" should equal "$4<--disallow-username-in-url><--version>
$5${auth}<-s><--head><http://one/api>
<-m><1>${auth}<-s><-o></dev/null><-w><%{http_code}><http://one/api/leader-check>
$4${auth}<-s><-w><\n%{http_code}><http://one/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306>"
    End

    It "stops when the curl capability probe reports an expired deadline"
      export response=probe_expired ORC_CLIENT_REQUEST_TIMEOUT=7
      When call takeover
      The status should equal 75
      The contents of file "$fixture/http" should be blank
    End
  End

  It "normalizes a single endpoint without leader checks"
    export ORC_CLIENT_REQUEST_TIMEOUT=7 ORCHESTRATOR_API=http://test
    When call takeover
    The status should equal 0
    The stdout should equal "mysql-1:3306"
    The contents of file "$fixture/args" should equal "-m 2 -s --head http://test
-m 7 -s -w \n%{http_code} http://test/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
  End

  It "does not probe after the client deadline"
    export ORC_CLIENT_REQUEST_TIMEOUT=0
    When call takeover
    The status should equal 75
    The contents of file "$fixture/http" should be blank
  End

  Describe "bounded client errors"
    Parameters
      timeout 75
      invalid 75
      empty 75
      object 75
      missing 75
      blank 75
      bad_key 75
      bad_host 75
      unknown 75
      error 1
    End
    It "maps '$1' to $2 and never resends the request"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT=7
      When call takeover
      The status should equal "$2"
      if [[ $1 == error ]]; then
        The stderr should include "takeover refused"
      else
        The stderr should not include "Cannot access orchestrator"
      fi
      The value "$(grep -c graceful-master "$fixture/http")" should equal 1
      The contents of file "$fixture/sleeps" should be blank
    End
  End

  Describe "authentication probes"
    Parameters
      unauthorized 1
      head_expired 75
    End
    It "propagates '$1' before takeover"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT=7
      When call takeover
      The status should equal "$2"
      if [[ $1 == unauthorized ]]; then
        The stderr should include "Cannot access orchestrator at http://test/api.  Check ORCHESTRATOR_API is configured correctly and orchestrator is running"
      else
        The stderr should be blank
      fi
      The contents of file "$fixture/http" should equal "0 2 HEAD"
    End
  End

  Describe "endpoint credentials in client diagnostics"
    Parameters
      unauthorized single '' 1
      unauthorized single 7 1
      unauthorized spaced '' 1
      unauthorized spaced 7 1
      unauthorized multiple '' 1
      unauthorized multiple 7 1
      unauthorized schemeless '' 1
      unauthorized schemeless 7 1
      unauthorized mixed '' 1
      unauthorized mixed 7 1
      timeout single '' 1
      timeout single 7 75
      timeout spaced '' 1
      timeout spaced 7 75
      timeout multiple '' 1
      timeout multiple 7 75
      timeout schemeless '' 1
      timeout schemeless 7 75
      timeout mixed '' 1
      timeout mixed 7 75
    End
    It "omits all userinfo on $1 with $2 endpoints and timeout '$3'"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT="$3"
      # Mark each fragment separately so partial redaction fails the test.
      first='http://canaryUser:canaryOne^canaryTwo:canaryThree@a:3000/api'
      second='http://canaryOther:canaryFour canaryFive@b:3000/api'
      case "$2" in
        single) ORCHESTRATOR_API=$first ;;
        spaced) ORCHESTRATOR_API=$second ;;
        multiple) ORCHESTRATOR_API="$first $second" ;;
        schemeless) ORCHESTRATOR_API=${first#http://} ;;
        mixed) ORCHESTRATOR_API="$first canaryOther:canaryFour@b:3000/api" ;;
      esac
      When call takeover
      The status should equal "$4"
      The stderr should not include canary
      if [[ $4 == 1 ]]; then
        The stderr should include "Cannot access orchestrator at <redacted>.  Check ORCHESTRATOR_API is configured correctly and orchestrator is running"
      else
        The stderr should be blank
      fi
    End
  End

  Describe "endpoint credentials during switchover"
    Parameters
      schemeless
      mixed
    End
    It "redacts $1 endpoints on every 401 precheck retry"
      export use_curl=yes response=unauthorized
      ORCHESTRATOR_API='canaryUser:canaryOne^canaryTwo@b:3000/api'
      if [[ $1 == mixed ]]; then
        ORCHESTRATOR_API="http://a:3000/api $ORCHESTRATOR_API"
      fi
      When call switchover
      The status should equal 1
      The stderr should include "ERROR[precheck]"
      The stderr should include "Cannot access orchestrator at <redacted>."
      The stderr should not include canary
      The value "$(grep -c ' HEAD$' "$fixture/http")" should equal 8
    End
  End

  It "uses b throughout switchover when every HEAD on a times out"
    export ORCHESTRATOR_API="http://a/api http://b/api" use_curl=yes latency=head_timeout
    When call switchover
    The status should equal 0
    The stderr should include "rc=0"
    The stdout should include '"OK"'
    The contents of file "$fixture/args" should not include "http://a/api/leader-check"
    The contents of file "$fixture/args" should include "-m 1 -s -w \n%{http_code} http://b/api/master/mysql-0"
    The contents of file "$fixture/args" should include "http://b/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
    The contents of file "$fixture/args" should include "-m 1 -s -w \n%{http_code} http://b/api/cluster/instance/mysql-0/3306"
    The contents of file "$fixture/args" should include "http://b/api/cluster-info/mysql-0"
    The contents of file "$fixture/args" should include "http://b/api/set-cluster-alias/mysql-1%3A3306?alias=business"
  End

  It "reaches b directly after a consumes the full HEAD cap"
    export ORCHESTRATOR_API="http://a/api http://b/api" ORC_CLIENT_REQUEST_TIMEOUT=7
    export latency=head_timeout
    When call takeover
    The status should equal 0
    The stdout should equal "mysql-1:3306"
    The contents of file "$fixture/args" should equal "-m 2 -s --head http://a/api
-m 1 -s -o /dev/null -w %{http_code} http://b/api/leader-check
-m 5 -s -w \n%{http_code} http://b/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
    The contents of file "$fixture/clock" should equal 2
  End

  It "sends takeover exactly once to b after a times out during the takeover HEAD"
    export ORCHESTRATOR_API="http://a/api http://b/api" use_curl=yes latency=takeover_head_timeout
    When call switchover
    The status should equal 0
    The stderr should include "elapsed=2s rc=0"
    The stdout should include '"OK"'
    The value "$(grep -c graceful-master "$fixture/http")" should equal 1
    The contents of file "$fixture/args" should include "-m 44 -s -w \n%{http_code} http://b/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
    The contents of file "$fixture/calls" should include "2 3 -c api -path cluster/instance/mysql-0/3306"
    The contents of file "$fixture/calls" should include "2 4 -c set-cluster-alias -i mysql-0 -alias business"
  End

  It "shortens HEAD when less than two seconds remain"
    export ORC_CLIENT_REQUEST_TIMEOUT=1 latency=full
    When call takeover
    The status should equal 75
    The contents of file "$fixture/http" should equal "0 1 HEAD"
  End

  It "skips a after a refused HEAD connection"
    export ORCHESTRATOR_API="http://a/api http://b/api" ORC_CLIENT_REQUEST_TIMEOUT=5
    export response=unreachable latency=discovery
    When call takeover
    The status should equal 0
    The stdout should equal "mysql-1:3306"
    The contents of file "$fixture/args" should equal "-m 2 -s --head http://a/api
-m 1 -s -o /dev/null -w %{http_code} http://b/api/leader-check
-m 3 -s -w \n%{http_code} http://b/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
  End

  It "discovers b when HEAD succeeds but the leader check on a times out"
    export ORCHESTRATOR_API="http://a/api http://b/api" ORC_CLIENT_REQUEST_TIMEOUT=5
    export response=leader_timeout latency=discovery
    When call takeover
    The status should equal 0
    The stdout should equal "mysql-1:3306"
    The contents of file "$fixture/args" should equal "-m 2 -s --head http://a/api
-m 1 -s -o /dev/null -w %{http_code} http://a/api/leader-check
-m 1 -s -o /dev/null -w %{http_code} http://b/api/leader-check
-m 2 -s -w \n%{http_code} http://b/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
  End

  It "stops before takeover when checking b consumes the remaining budget"
    export ORCHESTRATOR_API="http://a/api http://b/api" ORC_CLIENT_REQUEST_TIMEOUT=2
    export response=unreachable latency=discovery
    When call takeover
    The status should equal 75
    The contents of file "$fixture/http" should equal "0 2 HEAD
1 1 leader-check"
    The contents of file "$fixture/args" should include "http://b/api/leader-check"
    The contents of file "$fixture/args" should not include "http://a/api/leader-check"
    The contents of file "$fixture/clock" should equal 2
  End

  It "propagates status 75 from a leader probe without trying another node"
    export ORCHESTRATOR_API="http://a/api http://b/api" ORC_CLIENT_REQUEST_TIMEOUT=5
    export response=leader_expired
    When call takeover
    The status should equal 75
    The contents of file "$fixture/http" should equal "0 2 HEAD
0 1 leader-check"
  End

  Describe "routed leader discovery and normalized fallback"
    Parameters
      routed b
      fallback a
    End
    It "tries all direct checks before routing, then uses $2 for $1"
      export ORCHESTRATOR_API="http://a http://b/" response="$1"
      When call takeover
      The status should equal 0
      The stdout should equal "mysql-1:3306"
      The contents of file "$fixture/args" should equal "-s --head http://a
-m 1 -s -o /dev/null -w %{http_code} http://a/api/leader-check
-m 1 -s -o /dev/null -w %{http_code} http://b/api/leader-check
-m 1 -s -o /dev/null -w %{http_code} http://a/api/routed-leader-check
-m 1 -s -o /dev/null -w %{http_code} http://b/api/routed-leader-check
-s -w \n%{http_code} http://$2/api/graceful-master-takeover-auto/mysql-0/mysql-1/3306"
    End
  End

  It "keeps failed prechecks within budget when every curl consumes its full timeout"
    export use_curl=yes latency=full response=bad_master
    When call switchover
    The status should equal 1
    The stderr should include "ERROR[precheck]"
    The contents of file "$fixture/http" should equal "0 2 HEAD
2 1 master/mysql-0
4 2 HEAD
6 1 master/mysql-0"
    The contents of file "$fixture/clock" should equal 7
  End

  It "cannot start a fresh alias request after cluster-info uses the remaining budget"
    export latency=slow_lookup ORC_CLIENT_REQUEST_TIMEOUT=4
    When run "$BASH" "$fixture/orchestrator-client" -c set-cluster-alias -i mysql-0 -alias business
    The status should equal 75
    The contents of file "$fixture/http" should equal "0 2 HEAD
0 4 cluster-info/mysql-0"
    The contents of file "$fixture/clock" should equal 4
  End

  Describe "alias response errors"
    Parameters
      bad_lookup 75
      bad_alias 75
      alias_error 1
    End
    It "maps $1 to $2"
      export response="$1" ORC_CLIENT_REQUEST_TIMEOUT=4
      When run "$BASH" "$fixture/orchestrator-client" -c set-cluster-alias -i mysql-0 -alias business
      The status should equal "$2"
      The stderr should not include "Cannot access orchestrator"
      if [[ $1 == bad_lookup ]]; then
        The contents of file "$fixture/http" should not include "set-cluster-alias/"
      fi
    End
  End

  Describe "unacknowledged requests"
    Parameters
      empty
      object
      missing
      bad_key
      bad_host
    End
    It "confirms topology on '$1' before persisting the alias"
      export use_curl=yes response="$1"
      When call switchover
      The status should equal 0
      The stderr should include "rc=75"
      The stderr should not include "ERROR[orc-explicit]"
      The stdout should include '"OK"'
      The value "$(grep -c graceful-master "$fixture/http")" should equal 1
      The contents of file "$fixture/http" should include "cluster/instance/mysql-0/3306"
    End
  End

  It "bounds a slow switch including discovery, authentication and both alias requests"
    export use_curl=yes latency=slow response=timeout
    When call switchover
    The status should equal 0
    The stdout should include '"OK"'
    The stderr should include "started at 2026-12-20T22:57:03+08:00"
    The stderr should include "ended at 2026-12-20T22:57:46+08:00 elapsed=43s rc=75"
    The contents of file "$fixture/http" should equal "0 2 HEAD
1 2 master/mysql-0
3 2 HEAD
4 42 graceful-master-takeover-auto/mysql-0/mysql-1/3306
46 2 HEAD
47 2 cluster/instance/mysql-0/3306
49 2 HEAD
50 3 cluster-info/mysql-0
51 2 set-cluster-alias/mysql-1%3A3306?alias=business"
    The contents of file "$fixture/clock" should equal 53
    The contents of file "$fixture/mysql-args" should be blank
  End

  verify_chart_client() {
    helm template mysql .. --show-only templates/scripts.yaml | ruby -ryaml -e '
      scripts = YAML.load_stream(STDIN.read).find { |cm| cm["metadata"]["name"] == "mysql-orc-actions-scripts" }
      abort "client mismatch" unless scripts["data"]["orchestrator-client"] == File.read("../scripts/orchestrator-client.sh")
    '
  }

  It "renders the exact chart client with the switchover script"
    When call verify_chart_client
    The status should equal 0
  End
End
