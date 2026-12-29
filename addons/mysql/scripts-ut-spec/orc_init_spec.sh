# shellcheck shell=bash
# Empty strings in ShellSpec Parameters are test inputs.
# shellcheck disable=SC2286

Describe 'MySQL Orchestrator initialization'
  setup() {
    fixture=$(mktemp -d)
    export PATH="$fixture:$PATH" CALLS="$fixture/calls" SQL="$fixture/sql" PROBES="$fixture/probes"
    export ORCHESTRATOR_API=http://orc:3000 ORC_ENDPOINTS=orc:3000
    export CLUSTER_NAME=business
    export MYSQL_ROOT_USER=root MYSQL_ROOT_PASSWORD=test-root
    export ORC_TOPOLOGY_USER=monitor ORC_TOPOLOGY_PASSWORD=test-monitor
    export PROBE_FAIL=0 ALTER_FAIL=0
    export POD_NAME=mysql-0 MYSQL_POD_FQDN_LIST=mysql-0,mysql-1
    export CLUSTERS='[]' PEERS='[]' MASTER=mysql-1:3306 ROUND=0
    export FAULT_PATH= STATUS=200 BODY= RETRY= SQL_FAIL=0
    unset ORC_CLIENT_REQUEST_TIMEOUT
    : > "$CALLS"
    : > "$SQL"
    : > "$PROBES"
    ln -s "$(command -v sed)" "$fixture/gsed"
    cp ../scripts/orchestrator-client.sh "$fixture/client"
    sed 's|/scripts/orchestrator-client|client|g' ../scripts/init-mysql-instance-for-orc.sh > "$fixture/init"
    cat >> "$fixture/init" <<'INIT'

date() { echo 0; }
sleep() {
  SECONDS=$((SECONDS + ${TIME_STEP:-$1}))
  ROUND=$((ROUND + 1))
}
mysql() {
  local sql arg
  if [[ "$*" == *'-e SELECT 1;'* ]]; then
    for arg in "$@"; do
      case "$arg" in
        -h*|--host|--host=*|--protocol=tcp|--protocol=TCP) exit 99 ;;
      esac
    done
    [[ " $* " == *" -u $ORC_TOPOLOGY_USER "* && $MYSQL_PWD == "$ORC_TOPOLOGY_PASSWORD" ]] || exit 99
    echo probe >> "$PROBES"
    return "$PROBE_FAIL"
  fi
  sql=$(cat)
  case "$sql" in
    *'CREATE USER IF NOT EXISTS'*)
      [[ $sql != *'ALTER USER'* && $MYSQL_PWD == "$MYSQL_ROOT_PASSWORD" ]] || exit 99
      echo create >> "$SQL"
      return "$SQL_FAIL" ;;
    *'ALTER USER'*)
      [[ $MYSQL_PWD == "$MYSQL_ROOT_PASSWORD" ]] || exit 99
      echo alter >> "$SQL"
      return "$ALTER_FAIL" ;;
    *'RESET SLAVE'*) echo reset >> "$SQL" ;;
    *'CHANGE MASTER TO'*) sed -n "s/^MASTER_HOST='\([^']*\)',/change \1/p" <<< "$sql" >> "$SQL" ;;
    *) exit 99 ;;
  esac
}
"$@"
INIT
    cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ $* == *--head* || $* == *--version* ]] && exit 0
url=${!#}
path=${url#*/api/}
echo "$path" >> "$CALLS"
status=200
case "$path" in
  clusters-info)
    body=$CLUSTERS
    case "$RETRY:$ROUND" in
      recover:0) status=503; body='[]' ;;
      recover:1) exit 52 ;;
      wait:0) body='[]' ;;
    esac ;;
  search\?*) body=$PEERS ;;
  master/*) body='{"ClusterName":"'"$MASTER"'"}' ;;
  cluster-info/*) body='{"ClusterName":"'"$MASTER"'","ClusterAlias":"business"}' ;;
  discover/*|set-cluster-alias/*) body='{"Code":"OK"}' ;;
  *) exit 99 ;;
esac
if [[ $path == "$FAULT_PATH" ]]; then
  case $STATUS in
    7|52) exit "$STATUS" ;;
    28) [[ $1 == -m ]] && exit 28 ;;
    *) status=$STATUS; body=$BODY ;;
  esac
fi
printf '%s' "$body"
if [[ $* == *' -w '* ]]; then printf '\n%s' "$status"; fi
CURL
    chmod +x "$fixture/client" "$fixture/curl"
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  registered='[{"ClusterAlias":"business","ClusterName":"mysql-1:3306"}]'

  Describe 'uncertain topology'
    Parameters
      'clusters-info' 503 '[]'
      'clusters-info' 502 ''
      'clusters-info' 500 '{"Code":"ERROR","Message":"database is locked"}'
      'clusters-info' 200 ''
      'clusters-info' 200 'null'
      'clusters-info' 200 '{}'
      'clusters-info' 200 '[{}]'
      'clusters-info' 200 '[] []'
      'clusters-info' 200 'invalid JSON'
      'clusters-info' 52 ''
      'clusters-info' 7 ''
      'clusters-info' 28 ''
      'clusters-info' 200 '[{"ClusterAlias":"business","ClusterName":"\n"}]'
      'clusters-info' 200 '[{"ClusterAlias":"business","ClusterName":"mysql-0:3306"},{"ClusterAlias":"business","ClusterName":"mysql-1:3306"}]'
      'master/mysql-1:3306' 500 '{"Code":"ERROR","Message":"No masters found"}'
      'master/mysql-1:3306' 200 ''
      'master/mysql-1:3306' 200 'null'
      'search?s=mysql-1' 503 '[]'
      'search?s=mysql-1' 28 ''
      'search?s=mysql-1' 200 ''
      'search?s=mysql-1' 200 '[{}]'
      'search?s=mysql-1' 200 '[{"Key":{"Hostname":"mysql-1"},"ClusterName":"\n"}]'
      'search?s=mysql-1' 200 '[{"Key":{"Hostname":"mysql-1"},"ClusterName":""}]'
      'search?s=mysql-1' 200 '[{"Key":{"Hostname":"mysql-1"},"ClusterName":"a:3306"},{"Key":{"Hostname":"mysql-1"},"ClusterName":"b:3306"}]'
    End
    It 'times out without registering pod zero or resetting replication'
      export TIME_STEP=50  # Advance to the deadline on the first retry.
      FAULT_PATH=$1 STATUS=$2 BODY=$3
      if [[ $1 == master/* ]]; then CLUSTERS=$registered; fi
      When run bash "$fixture/init" setup_master_slave
      The status should equal 1
      The stdout should include 'Checking topology info'
      The stderr should include 'Failed to query Orchestrator topology before timeout'
      The contents of file "$CALLS" should include "$1"
      The contents of file "$CALLS" should not include 'discover/'
      The contents of file "$SQL" should be blank
    End
  End

  It 'passes the request budget to curl and propagates the client timeout'
    export ORC_CLIENT_REQUEST_TIMEOUT=1
    FAULT_PATH=clusters-info STATUS=28
    When run bash "$fixture/init" orc_client -c api -path clusters-info
    The status should equal 75
    The stdout should be blank
  End

  It 'reattaches pod zero after a 503 and a disconnect'
    CLUSTERS=$registered RETRY=recover
    When run bash "$fixture/init" setup_master_slave
    The status should be success
    The stderr should include 'retrying'
    The stdout should include 'Master info: mysql-1:3306'
    The contents of file "$SQL" should equal $'create\nchange mysql-1'
  End

  It 'registers pod zero only after checking every peer including itself'
    MYSQL_POD_FQDN_LIST=' mysql-1 '
    When run bash "$fixture/init" setup_master_slave
    The status should be success
    The stdout should include 'Cluster alias set successfully'
    The contents of file "$CALLS" should include $'clusters-info\nsearch?s=mysql-1\nsearch?s=mysql-0\ndiscover/'
    The contents of file "$SQL" should equal $'create\nreset'
  End

  It 'waits on pod one for pod zero to register'
    POD_NAME=mysql-1 MASTER=mysql-0:3306 RETRY=wait
    CLUSTERS='[{"ClusterAlias":"business","ClusterName":"mysql-0:3306"}]'
    When run bash "$fixture/init" setup_master_slave
    The status should be success
    The stdout should include 'Waiting for master info'
    The contents of file "$SQL" should equal $'create\nchange mysql-0'
  End

  It 'ignores unrelated aliases and substring matches'
    CLUSTERS='[{"ClusterAlias":"prod-business","ClusterName":"unrelated"}]'
    PEERS='[{"Key":{"Hostname":"mysql-10"}},{"Key":{"Hostname":"prod-mysql-0"}},{"Key":{"Hostname":"mysql-0-extra"}}]'
    When run bash "$fixture/init" find_cluster_master
    The status should equal 2
    The stdout should be blank
    The contents of file "$CALLS" should equal $'clusters-info\nsearch?s=mysql-0\nsearch?s=mysql-1'
  End

  Describe 'missing alias after takeover'
    Parameters
      'mysql-0' 200
      'mysql-0.mysql-headless' 200
      'mysql-0.mysql-headless.dev.svc.cluster.local' 500
    End
    It 'uses the peer topology even when repairing the alias fails'
      PEERS='[{"Key":{"Hostname":"'"$1"'"},"ClusterName":"mysql-0:3306"}]'
      FAULT_PATH='set-cluster-alias/mysql-1%3A3306?alias=business' STATUS=$2 BODY='{"Code":"OK"}'
      When run bash "$fixture/init" setup_master_slave
      The status should be success
      The stdout should include 'Master info: mysql-1:3306'
      if [[ $2 == 500 ]]; then
        The stderr should include 'Could not repair cluster alias'
      else
        The stderr should include 'OK'
      fi
      The contents of file "$CALLS" should include "$FAULT_PATH"
      The contents of file "$SQL" should equal $'create\nchange mysql-1'
    End
  End

  It 'creates the monitoring user before returning on the recorded master'
    POD_NAME=mysql-1 CLUSTERS=$registered
    When run bash "$fixture/init" setup_master_slave
    The status should be success
    The stdout should include 'This instance is the master'
    The contents of file "$SQL" should equal create
  End

  It 'fails initialization if creating the monitoring user fails'
    POD_NAME=mysql-1 CLUSTERS=$registered SQL_FAIL=1
    When run bash "$fixture/init" setup_master_slave
    The status should equal 1
    The stdout should not include 'This instance is the master'
    The stderr should include 'Failed to create MySQL user for Orchestrator'
    The contents of file "$SQL" should equal create
    The contents of file "$PROBES" should be blank
  End

  It 'skips ALTER USER when the monitoring credentials work over the local socket'
    When run bash "$fixture/init" create_mysql_user
    The status should be success
    The stdout should include 'Grant Permissions completed'
    The contents of file "$PROBES" should equal probe
    The contents of file "$SQL" should equal create
  End

  It 'updates the monitoring password only after a failed login'
    PROBE_FAIL=1
    When run bash "$fixture/init" create_mysql_user
    The status should be success
    The stdout should include 'Grant Permissions completed'
    The contents of file "$PROBES" should equal probe
    The contents of file "$SQL" should equal $'create\nalter'
  End

  It 'fails initialization if updating the monitoring password fails'
    POD_NAME=mysql-1 CLUSTERS=$registered PROBE_FAIL=1 ALTER_FAIL=1
    When run bash "$fixture/init" setup_master_slave
    The status should equal 1
    The stdout should not include 'This instance is the master'
    The stderr should include 'Failed to update MySQL user password for Orchestrator'
    The contents of file "$PROBES" should equal probe
    The contents of file "$SQL" should equal $'create\nalter'
  End
End
