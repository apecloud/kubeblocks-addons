# shellcheck shell=bash

Describe 'Orchestrator preTerminate'
  setup() {
    fixture=$(mktemp -d)
    unset ORC_CLIENT_REQUEST_TIMEOUT
    export CALLS="$fixture/calls" PATH="$fixture:$PATH" CLUSTER_NAME=business KB_AGENT_POD_NAME=business-mysql-0
    export CLUSTER_COMPONENT_NAME=business-mysql CLUSTER_NAMESPACE=dev
    export MEMBER='[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"business-mysql-1:3306"}]'
    export SEARCH_BEFORE='[]' SEARCH_AFTER='[]'
    export BEFORE='[{"ClusterName":"mysql-0:3306","ClusterAlias":"business"}]' AFTER='[]'
    export FAULT='' STAGE='' ORC_PRETERMINATE_CLIENT_TIMEOUT_SECONDS=8
    : > "$CALLS"
    sed 's|/scripts/orchestrator-client|chart-client|g' ../scripts/orc-preterminate.sh > "$fixture/action"
    ln -s client "$fixture/chart-client"
    printf '#!/bin/sh\nexit 0\n' > "$fixture/sleep"
    cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
case "$2" in
  api)
    case "$4" in
      clusters-info) [[ ! -s "$CALLS" ]] && step=before || step=after ;;
      search\?s=*) step=search ;;
      *) exit 99 ;;
    esac ;;
  forget-cluster) step=forget ;;
  *) exit 99 ;;
esac
echo "$*" >> "$CALLS"
if [[ "$STAGE" == "$step" ]]; then
  case "$FAULT" in
    offline) echo 'orchestrator-client[42]: Cannot access orchestrator at http://orc.' >&2; exit 1 ;;
    denied) echo 'permission denied' >&2; exit 1 ;;
    rejected-after-retry) printf '%s\n' 'curl: (7) Connection refused' 'permission denied' >&2; exit 1 ;;
    api-error) echo '{"Code":"ERROR","Message":"denied"}'; exit 1 ;;
    lost-response) exit 75 ;;
    hang) /bin/sleep 15 & echo "$!" > "$CALLS.child"; wait ;;
  esac
fi
case "$step" in
  before) printf '%s' "$BEFORE" ;;
  after) printf '%s' "$AFTER" ;;
  search)
    if grep -q '^-c forget-cluster ' "$CALLS"; then echo "$SEARCH_AFTER"; else echo "$SEARCH_BEFORE"; fi ;;
esac
CLIENT
    chmod +x "$fixture/client" "$fixture/sleep"
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  It 'never forgets a similarly named cluster when the target is absent from shared Orchestrator'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"prod-db-mysql-0:3306","ClusterAlias":"prod-db"}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"prod-db-mysql-0","Port":3306},"ClusterName":"prod-db-mysql-0:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=db-mysql-0'
    The stdout should include 'absent'
  End

  It 'never forgets the same Pod name in another namespace'
    BEFORE='[{"ClusterName":"prod-primary:3306","ClusterAlias":""}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"business-mysql-0.business-mysql-headless.prod.svc.cluster.local","Port":3306},"ClusterName":"prod-primary:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    The stdout should include 'absent'
  End

  It 'ignores the same Pod name in another namespace on readback'
    BEFORE='[{"ClusterName":"dev-primary:3306","ClusterAlias":""},{"ClusterName":"prod-primary:3306","ClusterAlias":""}]'
    AFTER='[{"ClusterName":"prod-primary:3306","ClusterAlias":""}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"business-mysql-0.business-mysql-headless.dev.svc.cluster.local","Port":3306},"ClusterName":"dev-primary:3306"}]'
    SEARCH_AFTER='[{"Key":{"Hostname":"business-mysql-0.business-mysql-headless.prod.svc.cluster.local","Port":3306},"ClusterName":"prod-primary:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0\n-c forget-cluster -i dev-primary:3306\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    The stdout should include 'successfully removed'
  End

  It 'never forgets a foreign primary found through a short replica hostname'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"db-mysql-0.db-mysql-headless","Port":3306},"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=db-mysql-0'
    The stdout should include 'absent'
  End

  It 'searches for the local primary when all matching aliases are foreign'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306","ClusterAlias":""},
             {"ClusterName":"db-mysql-1.db-mysql-headless.staging.svc.cluster.local:3306","ClusterAlias":"db"},
             {"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    AFTER='[{"ClusterName":"db-mysql-1.db-mysql-headless.staging.svc.cluster.local:3306","ClusterAlias":"db"},
            {"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"db-mysql-0.db-mysql-headless","Port":3306},"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306"}]'
    SEARCH_AFTER='[{"Key":{"Hostname":"db-mysql-0.db-mysql-headless","Port":3306},"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=db-mysql-0\n-c forget-cluster -i db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306\n-c api -path clusters-info\n-c api -path search?s=db-mysql-0'
    The stdout should include 'successfully removed'
  End

  It 'never forgets a matching alias that only belongs to another namespace'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local","Port":3306},"ClusterName":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=db-mysql-0'
    The stdout should include 'absent'
  End

  It 'does not infer a local target from a shared alias even if search could find one'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"},
             {"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306","ClusterAlias":"db"}]'
    SEARCH_BEFORE='[{"Key":{"Hostname":"db-mysql-0","Port":3306},"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The stderr should include 'Warning'
    The stdout should be blank
    The contents of file "$CALLS" should equal '-c api -path clusters-info'
  End

  It 'ignores a matching alias for another headless service in the same namespace'
    BEFORE='[{"ClusterName":"other-0.other-headless.dev.svc.cluster.local:3306","ClusterAlias":"business"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    The stdout should include 'absent'
  End

  Describe 'unverified aliases'
    Parameters
      'empty identity' '[""]'
      'invalid identity' '["bad name"]'
      'two local' '["business-mysql-0.business-mysql-headless.dev.svc:3306","business-mysql-1.business-mysql-headless.dev.svc:3306"]'
      'two local and one foreign' '["business-mysql-0.business-mysql-headless.dev.svc:3306","business-mysql-1.business-mysql-headless.dev.svc:3306","business-mysql-0.business-mysql-headless.prod.svc:3306"]'
      'alias is also a name' '["business-mysql-0.business-mysql-headless.prod.svc:3306","business"]'
    End
    It 'warns without searching or forgetting when the alias has no unique valid target'
      BEFORE=$(jq 'map({ClusterName:.,ClusterAlias:"business"})' <<< "$2")
      When run bash "$fixture/action"
      The status should be success
      The stderr should include 'Warning'
      The stdout should be blank
      The contents of file "$CALLS" should equal '-c api -path clusters-info'
    End
  End

  Describe 'uncontested aliases'
    Parameters
      business-mysql-1.business-mysql-headless.dev.svc.cluster.local:3306 business-mysql dev
      business-mysql-1.business-mysql-headless.dev.svc.cluster.local:3306 '' ''
      10.0.0.5:3306 business-mysql dev
      mysql.internal:3306 business-mysql dev
    End
    It 'keeps the alias for a local cluster or an identity without namespace information'
      BEFORE='[{"ClusterName":"'"$1"'","ClusterAlias":"business"}]'
      CLUSTER_COMPONENT_NAME=$2 CLUSTER_NAMESPACE=$3
      When run bash "$fixture/action"
      The status should be success
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
      The stdout should include 'successfully removed'
    End
  End

  It 'forgets the last cluster by alias and confirms its absence'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
  End

  It 'fails if the original cluster remains after its alias is reset'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-1:3306","ClusterAlias":"db"}]'
    AFTER='[{"ClusterName":"db-mysql-1:3306","ClusterAlias":"db-mysql-1:3306"}]'
    SEARCH_AFTER='[]'
    When run bash "$fixture/action"
    The status should equal 1
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias db\n-c api -path clusters-info'
  End

  It 'ignores similar hostnames and other ports on readback'
    SEARCH_AFTER='[{"Key":{"Hostname":"prod-business-mysql-0","Port":3306},"ClusterName":"prod"},
                   {"Key":{"Hostname":"business-mysql-0.other-headless.dev.svc.cluster.local","Port":3306},"ClusterName":"other"},
                   {"Key":{"Hostname":"business-mysql-0","Port":3307},"ClusterName":"other"}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
  End

  It 'skips the delete when the cluster is already absent'
    BEFORE='[]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'absent'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
  End

  It 'forgets the resolved identity once and verifies it when the business alias is missing'
    SEARCH_BEFORE='[{"Key":{"Hostname":"prod-business-mysql-0","Port":3306},"ClusterName":"prod"},
                    {"Key":{"Hostname":"business-mysql-0.business-mysql-headless","Port":3306},"ClusterName":"business-mysql-1:3306"}]'
    BEFORE='[{"ClusterName":"business-mysql-1:3306","ClusterAlias":"business-mysql-1:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0\n-c forget-cluster -i business-mysql-1:3306\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
  End

  It 'fails if readback still lists the resolved identity after the instance was forgotten'
    SEARCH_BEFORE=$MEMBER
    BEFORE='[{"ClusterName":"business-mysql-1:3306","ClusterAlias":"other"}]' AFTER=$BEFORE
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
  End

  It 'fails if the instance still resolves despite an empty list on readback'
    SEARCH_AFTER=$MEMBER
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
  End

  Describe 'invalid instance search after an acknowledged forget'
    Parameters
      'empty object' '{}'
      'empty body' ''
    End
    It 'fails verification even when the cluster list is empty'
      SEARCH_AFTER=$2
      When run bash "$fixture/action"
      The status should equal 1
      The stderr should include 'Invalid Orchestrator instance search response'
      The stdout should be blank
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    End
  End

  Describe 'invalid instance search'
    Parameters
      1 'null'
      2 '[{}]'
      3 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":""}]'
      4 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"bad name"}]'
      5 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"one"},{"Key":{"Hostname":"business-mysql-0.business-mysql-headless","Port":3306},"ClusterName":"two"}]'
    End
    It 'warns and skips an unverified target'
      BEFORE='[]' SEARCH_BEFORE=$2
      When run bash "$fixture/action"
      The status should be success
      The stderr should include 'Warning'
      The stdout should be blank
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    End
  End

  It 'fails after a lost response if the resolved target remains alongside a foreign alias'
    STAGE=forget FAULT=lost-response
    BEFORE='[{"ClusterName":"business-mysql-0.business-mysql-headless.prod.svc:3306","ClusterAlias":"business"},
             {"ClusterName":"business-mysql-1:3306","ClusterAlias":""}]'
    AFTER=$BEFORE SEARCH_BEFORE=$MEMBER
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0\n-c forget-cluster -i business-mysql-1:3306\n-c api -path clusters-info'
  End

  Describe 'invalid cluster list after a lost forget response'
    Parameters
      'empty body' ''
      'error object' '{"error":"service unavailable"}'
    End
    It 'warns and allows deletion without replaying the write or claiming success'
      STAGE=forget FAULT=lost-response AFTER=$2
      When run bash "$fixture/action"
      The status should be success
      The stderr should include 'Warning'
      The stdout should be blank
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info'
    End
  End

  It 'warns after a lost response if the readback cannot establish the cluster identity'
    STAGE=forget FAULT=lost-response
    SEARCH_AFTER='[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":""}]'
    When run bash "$fixture/action"
    The status should be success
    The stderr should include 'Warning'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
  End

  use_chart_client() {
    export ORCHESTRATOR_API=http://fixture/api CHART_CLIENT_SCRIPT="$PWD/../scripts/orchestrator-client.sh"
    rm "$fixture/chart-client"
    printf '#!/bin/bash\nexec bash "$CHART_CLIENT_SCRIPT" "$@"\n' > "$fixture/chart-client"
    chmod +x "$fixture/chart-client"
    [[ $(uname) != Darwin ]] || ln -s "$(command -v sed)" "$fixture/gsed"
  }

  Describe 'lost forget response'
    Parameters
      db 52
      db-mysql-0:3306 56
    End
    It 'reads back without replaying a write that could forget a similarly named cluster'
      use_chart_client
      CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
      export DISCONNECT=$2
      AFTER='[{"ClusterName":"prod-db-mysql-0:3306","ClusterAlias":"prod-db"}]'
      jq --arg alias "$1" '. + [{"ClusterName":"db-mysql-0:3306","ClusterAlias":$alias}]' <<< "$AFTER" > "$CALLS.clusters"
      lookup=clusters-info
      if [[ $1 != db ]]; then lookup+=$'\nsearch?s=db-mysql-0'; fi
      cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ " $* " == *' --head '* ]] && exit 0
url=${!#}
path=${url#"$ORCHESTRATOR_API/"}
echo "$path" >> "$CALLS"
case "$path" in
  clusters-info) cat "$CALLS.clusters" ;;
  search\?s=db-mysql-0)
    jq '[.[] | {Key:{Hostname:(.ClusterName | split(":")[0]),Port:3306},ClusterName}]' "$CALLS.clusters" ;;
  forget-cluster/*)
    if grep -q '"db-mysql-0:3306"' "$CALLS.clusters"; then
      echo "$AFTER" > "$CALLS.clusters"
      exit "$DISCONNECT"
    fi
    # A replay can resolve the same hint to the only remaining fuzzy match.
    echo '[]' > "$CALLS.clusters"
    echo '{"Code":"OK"}' ;;
  *) exit 99 ;;
esac
if [[ $* == *' -w '* ]]; then printf '\n200'; fi
CURL
      chmod +x "$fixture/curl"
      When run bash "$fixture/action"
      The status should be success
      The contents of file "$CALLS" should equal "$lookup"$'\nforget-cluster/'"$1"$'\nclusters-info\nsearch?s=db-mysql-0'
      The contents of file "$CALLS.clusters" should equal "$AFTER"
      The stdout should include 'successfully removed'
    End
  End

  It 'propagates an HTTP 403 from the chart client after exactly one forget request'
    use_chart_client
    cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ " $* " == *' --head '* ]] && exit 0
echo "${!#}" >> "$CALLS"
status=200
case "${!#}" in
  */clusters-info) echo "$BEFORE" ;;
  */forget-cluster/business)
    status=403
    echo '{"Code":"ERROR","Message":"permission denied"}'
    if [[ " $* " == *' --fail-with-body '* ]]; then exit 22; fi ;;
  *) exit 99 ;;
esac
if [[ $* == *' -w '* ]]; then printf '\n%s' "$status"; fi
CURL
    chmod +x "$fixture/curl"
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'failed'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'http://fixture/api/clusters-info\nhttp://fixture/api/forget-cluster/business'
  End

  Describe 'jq 1.6 exit status on empty input'
    use_jq_16_empty_input() {
      export REAL_JQ="$(command -v jq)"
      cat > "$fixture/jq" <<'JQ'
#!/bin/bash
if [[ $1 == -e ]]; then
  input=$(cat)
  [[ -n "$input" ]] || exit 0
  exec "$REAL_JQ" "$@" <<< "$input"
fi
exec "$REAL_JQ" "$@"
JQ
      chmod +x "$fixture/jq"
    }
    BeforeEach 'use_jq_16_empty_input'

    It 'verifies a lost write response without repeating the write'
      STAGE=forget FAULT=lost-response
      When run bash "$fixture/action"
      The status should be success
      The stdout should include 'successfully removed'
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    End

    It 'warns on a transport failure with empty stdout'
      STAGE=before FAULT=offline
      When run bash "$fixture/action"
      The status should be success
      The stderr should include 'Warning'
      The stdout should be blank
      The contents of file "$CALLS" should equal '-c api -path clusters-info'
    End
  End

  Describe 'transport failure'
    Parameters
      before
      forget
      after
      search
    End
    It 'warns and allows deletion without claiming cleanup'
      STAGE=$1 FAULT=offline
      When run bash "$fixture/action"
      The status should be success
      The stderr should include 'Warning'
      The stdout should not include 'successfully removed'
    End
  End

  Describe 'unconfirmed cleanup'
    Parameters
      forget denied
      forget rejected-after-retry
      before api-error
      after api-error
      search denied
      search api-error
    End
    It 'fails on an explicit rejection'
      STAGE=$1 FAULT=$2
      if [[ "$STAGE" == search ]]; then BEFORE='[]'; fi
      When run bash "$fixture/action"
      The status should be failure
      The stderr should not be blank
      The stdout should not include 'successfully removed'
    End
  End

  Describe 'invalid readback'
    Parameters
      1 ''
      2 null
      3 '{}'
      4 '[] []'
      5 '[{}]'
      6 'invalid'
    End
    It 'rejects missing or malformed cluster information'
      AFTER=$2
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'Invalid'
      The stdout should not include 'successfully removed'
    End
  End

  It 'fails if the cluster is still present by name'
    AFTER='[{"ClusterName":"business","ClusterAlias":"other"}]'
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
  End

  It 'rejects an empty cluster name before calling Orchestrator'
    CLUSTER_NAME=''
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'CLUSTER_NAME'
    The contents of file "$CALLS" should be blank
  End

  It 'skips cleanup with a warning when the shared budget is exhausted'
    ORC_PRETERMINATE_CLIENT_TIMEOUT_SECONDS=0
    When run bash "$fixture/action"
    The status should be success
    The stderr should include 'Warning'
    The contents of file "$CALLS" should be blank
  End

  It 'warns within one shared deadline even if a client descendant holds its pipes'
    ORC_PRETERMINATE_CLIENT_TIMEOUT_SECONDS=6 STAGE=after FAULT=hang
    printf '#!/bin/sh\n/bin/sleep 2\n' > "$fixture/sleep"
    timed_action() {
      ruby -ropen3 -e '
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        out, err, status = Open3.capture3("/bin/bash", ARGV[0])
        File.write(ARGV[1], ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).ceil)
        $stdout.write(out)
        $stderr.write(err)
        exit(status.exitstatus || 128 + status.termsig)
      ' "$fixture/action" "$fixture/elapsed_ms"
    }
    child_exited() {
      local state
      state=$(ps -o stat= -p "$(cat "$CALLS.child")") || return 0
      [[ "$state" == *Z* ]]
    }
    When call timed_action
    The status should be success
    The stderr should include 'Warning'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info'
    Assert [ -s "$CALLS.child" ]
    Assert child_exited
    Assert [ "$(cat "$fixture/elapsed_ms")" -lt 8000 ]
  End
End
