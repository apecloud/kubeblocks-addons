# shellcheck shell=bash

Describe 'Orchestrator preTerminate'
  setup() {
    fixture=$(mktemp -d)
    export CALLS="$fixture/calls" PATH="$fixture:$PATH" CLUSTER_NAME=business KB_AGENT_POD_NAME=business-mysql-0
    export CLUSTER_COMPONENT_NAME=business-mysql CLUSTER_NAMESPACE=dev
    export MEMBER='[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"business-mysql-1:3306"}]'
    export SEARCH_BEFORE='[]' SEARCH_AFTER='[]'
    export BEFORE='[{"ClusterName":"mysql-0:3306","ClusterAlias":"business"}]' AFTER='[]'
    export FAULT='' STAGE='' ORC_PRETERMINATE_CLIENT_TIMEOUT_SECONDS=8
    : > "$CALLS"
    sed -e 's|/scripts/orchestrator-client|chart-client|g' \
        -e 's|/kubeblocks/orchestrator-client|bundled-client|g' ../scripts/orc-preterminate.sh > "$fixture/action"
    ln -s client "$fixture/chart-client"
    ln -s client "$fixture/bundled-client"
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
  which-cluster) step=resolve ;;
  *) exit 99 ;;
esac
echo "$*" >> "$CALLS"
if [[ "$STAGE" == "$step" ]]; then
  case "$FAULT" in
    offline) echo 'orchestrator-client[42]: Cannot access orchestrator at http://orc.' >&2; exit 1 ;;
    denied) echo 'permission denied' >&2; exit 1 ;;
    rejected-after-retry) printf '%s\n' 'curl: (7) Connection refused' 'permission denied' >&2; exit 1 ;;
    api-error) echo '{"Code":"ERROR","Message":"denied"}'; exit 1 ;;
    hang) /bin/sleep 15 & echo "$!" > "$CALLS.child"; wait ;;
  esac
fi
case "$step" in
  before) printf '%s' "$BEFORE" ;;
  after) printf '%s' "$AFTER" ;;
  search|resolve)
    matches=$SEARCH_BEFORE
    if grep -q '^-c forget-cluster ' "$CALLS"; then matches=$SEARCH_AFTER; fi
    if [[ "$step" == search ]]; then
      echo "$matches"
    else
      # The old which-cluster lookup accepted a substring match.
      jq -r '.[0].ClusterName' <<< "$matches"
    fi ;;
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

  It 'forgets the local primary by short replica hostname and ignores the foreign primary on readback'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306","ClusterAlias":""},
             {"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    AFTER='[{"ClusterName":"db-mysql-1.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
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

  It 'forgets only the local cluster when aliases collide and ignores the remaining foreign alias'
    CLUSTER_NAME=db KB_AGENT_POD_NAME=db-mysql-0 CLUSTER_COMPONENT_NAME=db-mysql
    BEFORE='[{"ClusterName":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"},
             {"ClusterName":"db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306","ClusterAlias":"db"}]'
    AFTER='[{"ClusterName":"db-mysql-0.db-mysql-headless.prod.svc.cluster.local:3306","ClusterAlias":"db"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -i db-mysql-1.db-mysql-headless.dev.svc.cluster.local:3306\n-c api -path clusters-info\n-c api -path search?s=db-mysql-0'
    The stdout should include 'successfully removed'
  End

  It 'ignores a matching alias for another headless service in the same namespace'
    BEFORE='[{"ClusterName":"other-0.other-headless.dev.svc.cluster.local:3306","ClusterAlias":"business"}]'
    When run bash "$fixture/action"
    The status should be success
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    The stdout should include 'absent'
  End

  It 'does not guess between multiple local identities when a foreign alias conflicts'
    BEFORE='[{"ClusterName":"business-mysql-0.business-mysql-headless.prod.svc:3306","ClusterAlias":"business"},
             {"ClusterName":"business-mysql-0.business-mysql-headless.dev.svc:3306","ClusterAlias":"business"},
             {"ClusterName":"business-mysql-1.business-mysql-headless.dev.svc:3306","ClusterAlias":"business"}]'
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'ambiguous'
    The contents of file "$CALLS" should equal '-c api -path clusters-info'
  End

  It 'refuses a cluster identity identical to the conflicting alias'
    BEFORE='[{"ClusterName":"business-mysql-0.business-mysql-headless.prod.svc:3306","ClusterAlias":"business"},
             {"ClusterName":"business","ClusterAlias":"business"}]'
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'ambiguous'
    The contents of file "$CALLS" should equal '-c api -path clusters-info'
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

  Describe 'invalid instance search'
    Parameters
      1 'null'
      2 '[{}]'
      3 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":""}]'
      4 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"bad name"}]'
      5 '[{"Key":{"Hostname":"business-mysql-0","Port":3306},"ClusterName":"one"},{"Key":{"Hostname":"business-mysql-0.business-mysql-headless","Port":3306},"ClusterName":"two"}]'
    End
    It 'fails without forgetting an unverified target'
      BEFORE='[]' SEARCH_BEFORE=$2
      When run bash "$fixture/action"
      The status should be failure
      The stderr should include 'Invalid'
      The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c api -path search?s=business-mysql-0'
    End
  End

  It 'propagates an HTTP 403 from the chart client after exactly one forget request'
    export ORCHESTRATOR_API=http://fixture/api CHART_CLIENT_SCRIPT="$PWD/../scripts/orchestrator-client.sh"
    rm "$fixture/chart-client"
    printf '#!/bin/bash\nexec bash "$CHART_CLIENT_SCRIPT" "$@"\n' > "$fixture/chart-client"
    [[ $(uname) != Darwin ]] || ln -s "$(command -v sed)" "$fixture/gsed"
    cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ " $* " == *' --head '* ]] && exit 0
echo "${!#}" >> "$CALLS"
case "${!#}" in
  */clusters-info) echo "$BEFORE" ;;
  */forget-cluster/business)
    echo '{"Code":"ERROR","Message":"permission denied"}'
    if [[ " $* " == *' --fail-with-body '* ]]; then exit 22; fi ;;
  *) exit 99 ;;
esac
CURL
    chmod +x "$fixture/curl" "$fixture/chart-client"
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'failed'
    The stdout should not include 'successfully removed'
    The contents of file "$CALLS" should equal $'http://fixture/api/clusters-info\nhttp://fixture/api/forget-cluster/business'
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
