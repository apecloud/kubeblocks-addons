# shellcheck shell=bash

Describe 'Orchestrator preTerminate'
  setup() {
    fixture=$(mktemp -d)
    export CALLS="$fixture/calls" PATH="$fixture:$PATH" CLUSTER_NAME=business KB_AGENT_POD_NAME=business-mysql-0
    export RESOLVE_ERROR="2026-12-09 08:15:02 ERROR Unable to determine cluster name. clusterHint=$KB_AGENT_POD_NAME"
    export INSTANCE_BEFORE='' INSTANCE_AFTER=''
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
  clusters-alias|api)
    [[ ! -s "$CALLS" ]] && step=before || step=after ;;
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
  resolve)
    identity=$INSTANCE_BEFORE
    if grep -q '^-c forget-cluster ' "$CALLS"; then identity=$INSTANCE_AFTER; fi
    if [[ -z "$identity" ]]; then
      echo "$RESOLVE_ERROR" >&2
      exit 1
    fi
    echo "$identity" ;;
esac
CLIENT
    chmod +x "$fixture/client" "$fixture/sleep"
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  It 'forgets the last cluster by alias and confirms its absence'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c forget-cluster -alias business\n-c api -path clusters-info\n-c which-cluster -i business-mysql-0'
  End

  It 'confirms removal when Orchestrator reports no cluster info with a log prefix'
    RESOLVE_ERROR="2026-12-09 08:15:02 ERROR No cluster info found for $KB_AGENT_POD_NAME"
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
  End

  It 'fails when the prefixed unknown-instance error names a different pod'
    RESOLVE_ERROR="2026-12-09 08:15:02 ERROR Unable to determine cluster name. clusterHint=business-mysql-1"
    When run bash "$fixture/action"
    The status should equal 1
    The stderr should include 'which-cluster'
    The stdout should not include 'successfully removed'
  End

  It 'skips the delete when the cluster is already absent'
    RESOLVE_ERROR="Unable to determine cluster name. clusterHint=$KB_AGENT_POD_NAME"
    BEFORE='[]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'absent'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c which-cluster -i business-mysql-0'
  End

  It 'forgets the resolved identity once and verifies it when the business alias is missing'
    INSTANCE_BEFORE=business-mysql-1:3306
    BEFORE='[{"ClusterName":"business-mysql-1:3306","ClusterAlias":"business-mysql-1:3306"}]'
    When run bash "$fixture/action"
    The status should be success
    The stdout should include 'successfully removed'
    The contents of file "$CALLS" should equal $'-c api -path clusters-info\n-c which-cluster -i business-mysql-0\n-c forget-cluster -i business-mysql-1:3306\n-c api -path clusters-info\n-c which-cluster -i business-mysql-0'
  End

  It 'fails if readback still lists the resolved identity after the instance was forgotten'
    INSTANCE_BEFORE=business-mysql-1:3306
    BEFORE='[{"ClusterName":"business-mysql-1:3306","ClusterAlias":"other"}]' AFTER=$BEFORE
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
  End

  It 'fails if the instance still resolves despite an empty list on readback'
    INSTANCE_AFTER=business-mysql-1:3306
    When run bash "$fixture/action"
    The status should be failure
    The stderr should include 'still exists'
    The stdout should not include 'successfully removed'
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
      resolve denied
    End
    It 'fails on an explicit rejection'
      STAGE=$1 FAULT=$2
      if [[ "$STAGE" == resolve ]]; then BEFORE='[]'; fi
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
