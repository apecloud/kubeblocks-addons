# shellcheck shell=bash
# shellcheck disable=SC2034

validate_shell_type_and_version bash 4 &>/dev/null || exit 0
source ./utils.sh
common_library_file=$(mktemp)
generate_common_library "$common_library_file"

Describe "FalkorDB Cluster switchover"
  Include "$common_library_file"
  Include ../falkordb-cluster-scripts/falkordb-cluster-common.sh
  Include ../falkordb-cluster-scripts/falkordb-cluster-switchover.sh
  AfterAll 'rm -f "$common_library_file"'

  setup() {
    ut_mode=true
    calls=$(mktemp)
    echo 0 >"$calls.clock"
    CURRENT_POD_IP=192.0.2.1
    SERVICE_PORT=6379
    COMPONENT_REPLICAS=1
    CURRENT_SHARD_POD_NAME_LIST=a-1,a-2
    CURRENT_SHARD_POD_FQDN_LIST=a-1.svc,a-2.svc
    KB_SWITCHOVER_ROLE=primary
    unset CURRENT_POD_NAME KB_SWITCHOVER_CANDIDATE_NAME KB_SWITCHOVER_CANDIDATE_FQDN REDISCLI_AUTH
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=a-2:7002,a-10:7010
    REDIS_DEFAULT_PASSWORD="test-$RANDOM"
    REDIS_CLI_TLS_CMD="--tls --insecure"
    primary_id=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    candidate_id=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    other_id=cccccccccccccccccccccccccccccccccccccccc
    primary_row="$primary_id 2001:db8::1:9001@19001,a-1.svc myself,master - 0 0 1 connected 0-16383"
    replica_row="$candidate_id 2001:db8::2:9002@19002,a-2.svc slave $primary_id 0 0 1 connected"
    replica_1="dddddddddddddddddddddddddddddddddddddddd 192.0.2.11:9011@19011,a-1.svc slave $primary_id 0 0 1 connected"
    replica_3="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee 192.0.2.13:9013@19013,a-3.svc slave $primary_id 0 0 1 connected"
    remote_row="$other_id 192.0.2.3:9003@19003,d-0.svc master - 0 0 1 connected 8192-16383"
    scenario=normal
  }
  BeforeEach 'setup'
  AfterEach 'rm -f "$calls" "$calls.clock"'

  budget_now() { echo "$(<"$calls.clock")"; }
  sleep_when_ut_mode_false() {
    echo "$(( $(budget_now) + $1 ))" >"$calls.clock"
    if ! grep -q FAILOVER "$calls"; then echo "sleep $1" >>"$calls"; fi
  }

  timeout() {
    [[ $2 == redis-cli ]] || return 99
    if [[ $1 != 3 ]]; then
      [[ $1 == 1 || $1 == 2 ]] && grep -q FAILOVER "$calls" || return 99
    fi
    shift
    "$@"
  }
  redis-cli() {
    # Check before recording anything. Only the endpoint and Redis command are logged.
    [[ $* != *"$REDIS_DEFAULT_PASSWORD"* && $REDISCLI_AUTH == "$REDIS_DEFAULT_PASSWORD" ]] || return 98
    [[ $1 == --tls && $2 == --insecure && $3 == --raw && $4 == --no-auth-warning && $5 == -h && $7 == -p ]] || return 97
    local endpoint="$6 $8"
    shift 8
    printf '%s %s\n' "$endpoint" "$*" >>"$calls"
    case "$*" in
      "CLUSTER NODES")
        if [[ $endpoint == "192.0.2.1 6379" ]]; then
          case "$scenario" in
            single) echo "$primary_row"; return 0 ;;
            malformed) echo "garbage"; return 0 ;;
            empty) return 0 ;;
          esac
        elif [[ $endpoint == "2001:db8::1 9001" ]]; then
          case "$scenario" in
            no_primaries) return 0 ;;
            nodes_error) return 124 ;;
            unknown) echo "$primary_row"; return 0 ;;
            delayed|absent) printf '%s\n' "$primary_row" "$replica_row" "$remote_row"; return 0 ;;
            wrong_id) printf '%s\n' "$primary_row" "${replica_row/$candidate_id/$other_id}"; return 0 ;;
            truncated) printf '%s\n' "$primary_row" "$replica_row" "invalid"; return 0 ;;
          esac
        elif [[ $endpoint == "192.0.2.3 9003" ]]; then
          if [[ -n ${probe_cost:-} ]]; then echo "$probe_cost" >"$calls.clock"; fi
          printf '%s\n' "${primary_row/myself,/}" "${remote_row/master/myself,master}"
          if [[ $scenario == delayed && $(grep -c '192.0.2.3 9003 CLUSTER NODES' "$calls") -gt 1 ]]; then
            echo "$replica_row"
          fi
          return 0
        else
          return 1
        fi
        printf '%s\n' "$primary_row" "$replica_row"
        if [[ $scenario != multiple ]]; then
          echo "$other_id 192.0.2.3:9003@19003,d-0.svc master,fail? - 0 0 1 disconnected"
        fi ;;
      "CLUSTER MYID")
        [[ $endpoint == "a-2.svc 7002" ]] || return 1
        case "$scenario" in
          myid_denied) echo "NOPERM denied" ;;
          myid_invalid) echo "invalid-id" ;;
          myid_miss) echo "$other_id" ;;
          *) echo "$candidate_id" ;;
        esac ;;
      "INFO replication")
        if [[ $scenario == slow ]] && grep -q FAILOVER "$calls"; then
          sleep_when_ut_mode_false 3
          if (( $(budget_now) < 16 )); then echo "role:slave"; return 0; fi
        fi
        if [[ $scenario == promoted ]] || { [[ $scenario != stuck ]] && grep -q FAILOVER "$calls" && [[ $(grep -c 'INFO replication' "$calls") -ge 5 ]]; }; then
          echo "role:master"
        else
          printf 'role:slave\r\nmaster_host:2001:db8::1\r\nmaster_port:9001\r\n'
        fi ;;
      "CLUSTER INFO")
        [[ $endpoint == "2001:db8::1 9001" ]] || return 1
        case "$scenario" in
          single|unhealthy) printf 'cluster_state:fail\ncluster_slots_ok:16384\n' ;;
          incomplete) printf 'cluster_state:ok\ncluster_slots_ok:1638\n' ;;
          *) printf 'cluster_state:ok\r\ncluster_slots_ok:16384\r\n' ;;
        esac ;;
      "CLUSTER FAILOVER")
        case "$scenario" in
          denied) echo "NOPERM denied" ;;
          non_ok) echo QUEUED ;;
          *) echo OK ;;
        esac ;;
      *) return 1 ;;
    esac
  }

  It "switches at desired replicas=1 using the FQDN with its network port, and waits for promotion"
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should include "192.0.2.1 6379 CLUSTER NODES"
    The contents of file "$calls" should include "2001:db8::1 9001 CLUSTER INFO"
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
    The contents of file "$calls" should not include "192.0.2.3"
    The value "$(grep -c 'INFO replication' "$calls")" should eq 5
    The value "$(grep -c FAILOVER "$calls")" should eq 1
  End

  It "verifies a replica without hostname by MYID and uses its retained FQDN and network port"
    replica_row=${replica_row/,a-2.svc/}
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER MYID"
    The value "$(grep -c 'CLUSTER MYID' "$calls")" should eq 1
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
  End

  It "requires the advertised ID for a hostname-less replica"
    scenario=wrong_id
    replica_row=${replica_row/,a-2.svc/}
    When call cluster_switchover
    The status should eq 1
    The stderr should include "Cannot confirm candidate $candidate_id"
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER MYID"
    The contents of file "$calls" should not include FAILOVER
  End

  Context "hostname-less replicas"
    Parameters:value myid_denied myid_invalid
    It "stops on a MYID error even with another eligible replica ($1)"
      scenario=$1
      CURRENT_SHARD_POD_NAME_LIST=a-2,a-3
      CURRENT_SHARD_POD_FQDN_LIST=a-2.svc,a-3.svc
      replica_row="${replica_row/,a-2.svc/}
$replica_3"
      When call cluster_switchover
      The status should eq 1
      The stderr should include "Cluster switchover failed"
      The contents of file "$calls" should include "a-2.svc 7002 CLUSTER MYID"
      The contents of file "$calls" should not include FAILOVER
    End
  End

  It "rejects a MYID outside the healthy replica set"
    scenario=myid_miss
    replica_row=${replica_row/,a-2.svc/}
    When call cluster_switchover
    The status should eq 1
    The stderr should include "no eligible replica"
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER MYID"
    The contents of file "$calls" should not include FAILOVER
  End

  It "skips itself and retries MYID on the next retained pod after a transport failure"
    CURRENT_POD_NAME=a-0
    CURRENT_SHARD_POD_NAME_LIST=a-0,,a-1,a-2
    CURRENT_SHARD_POD_FQDN_LIST=a-0.svc,a-1.svc,a-2.svc
    primary_row=${primary_row/,a-1.svc/}
    replica_row=${replica_row/,a-2.svc/,}
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should not include "a-0.svc"
    The contents of file "$calls" should include "a-1.svc 6379 CLUSTER MYID"
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER MYID"
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
  End

  It "prefers ordinal 2 over 10 even when 10 is listed first"
    scenario=multiple
    replica_row="${replica_row/a-2.svc/a-10.svc}"
    replica_row="$replica_row
$other_id 192.0.2.2:9002@19002,a-2.svc slave $primary_id 0 0 1 connected"
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
  End

  It "orders the retained list by numeric ordinal before choosing a replica"
    CURRENT_SHARD_POD_NAME_LIST=a-10,a-2
    CURRENT_SHARD_POD_FQDN_LIST=a-10.svc,a-2.svc
    replica_row="$replica_row
${replica_3/a-3.svc/a-10.svc}"
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
    The contents of file "$calls" should not include MYID
  End

  Context "scaling down to ordinals 2 and 3"
    retain_two_and_three() {
      CURRENT_POD_NAME=a-0
      CURRENT_SHARD_POD_NAME_LIST=a-2,a-3
      CURRENT_SHARD_POD_FQDN_LIST=a-2.svc,a-3.svc
      primary_row=${primary_row/a-1.svc/a-0.svc}
    }
    BeforeEach 'retain_two_and_three'

    It "never contacts the lower ordinal replica being removed"
      replica_row="$replica_1
$replica_row
$replica_3"
      When call cluster_switchover
      The status should be success
      The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
      The contents of file "$calls" should not include "a-1"
      The contents of file "$calls" should not include MYID
      The value "$(grep -c FAILOVER "$calls")" should eq 1
    End

    It "fails when one retained replica is unhealthy and the other is unreachable"
      replica_row="$replica_1
${replica_row/slave/slave,fail?}"
      When call cluster_switchover
      The status should eq 1
      The stderr should include "no eligible replica for $primary_id among retained pods"
      The contents of file "$calls" should include "a-3.svc 6379 CLUSTER MYID"
      The contents of file "$calls" should not include "a-1"
      The contents of file "$calls" should not include "a-2"
      The contents of file "$calls" should not include FAILOVER
    End
  End

  It "skips a secondary without reading topology"
    KB_SWITCHOVER_ROLE=secondary
    When run cluster_switchover
    The status should be success
    The contents of file "$calls" should be blank
  End

  Context "replay"
    Parameters:value single replica slotless
    It "exits before checking cluster state on replay ($1)"
      scenario=$1
      if [[ $1 == replica ]]; then primary_row=${primary_row/myself,master/myself,slave}; fi
      if [[ $1 == slotless ]]; then primary_row=${primary_row% *}; fi
      When call cluster_switchover
      The status should be success
      The contents of file "$calls" should eq "192.0.2.1 6379 CLUSTER NODES"
    End
  End

  Context "replica selection"
    Parameters:value fail 'fail?' noaddr handshake disconnected wrong_shard
    It "rejects ineligible replicas ($1)"
      case "$1" in
        disconnected) replica_row=${replica_row/connected/disconnected} ;;
        wrong_shard) replica_row=${replica_row/$primary_id/$other_id} ;;
        *) replica_row=${replica_row/slave/slave,$1} ;;
      esac
      When call cluster_switchover
      The status should eq 1
      The stderr should include "no eligible replica"
      The contents of file "$calls" should not include FAILOVER
    End
  End

  Context "health checks"
    Parameters:value empty malformed unhealthy incomplete unknown no_primaries nodes_error truncated
    It "fails before failover when preconditions cannot be established ($1)"
      scenario=$1
      When call cluster_switchover
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include FAILOVER
    End
  End

  Context "failover"
    Parameters:value denied non_ok
    It "requires OK and verified promotion ($1)"
      scenario=$1
      When call cluster_switchover
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should include "CLUSTER FAILOVER"
    End
  End

  It "returns rc=3 without invoking redis-cli when a full call will not fit"
    action_deadline=2
    When call falkordb_cluster_cli a-2.svc 7002 INFO replication
    The status should eq 3
    The stderr should include "action budget exhausted"
    The contents of file "$calls" should be blank
  End

  It "does not issue FAILOVER with only 17 seconds left"
    action_budget=17
    When call cluster_switchover
    The status should eq 1
    The stderr should include "action budget exhausted"
    The contents of file "$calls" should include "CLUSTER INFO"
    The contents of file "$calls" should not include FAILOVER
  End

  It "allows FAILOVER with 18 seconds left and confirms promotion in the window"
    action_budget=18
    When call cluster_switchover
    The status should be success
    The value "$(grep -c 'CLUSTER FAILOVER' "$calls")" should eq 1
    The value "$(budget_now)" should eq 2
  End

  It "fails after 15 one-second promotion probes without repeating FAILOVER"
    scenario=stuck
    When call cluster_switchover
    The status should eq 1
    The stderr should include "did not become primary"
    The value "$(grep -c 'INFO replication' "$calls")" should eq 17
    The value "$(budget_now)" should eq 15
    The value "$(grep -c 'CLUSTER FAILOVER' "$calls")" should eq 1
  End

  It "counts slow INFO queries against the promotion window"
    scenario=slow
    When call cluster_switchover
    The status should eq 1
    The stderr should include "did not become primary"
    The value "$(grep -c 'CLUSTER FAILOVER' "$calls")" should eq 1
    The value "$(( $(budget_now) <= 15 ))" should eq 1
  End

  It "stops promotion polling immediately on rc=3"
    action_deadline=2
    When call wait_for_promotion a-2 a-2.svc 7002
    The status should eq 1
    The stderr should include "action budget exhausted"
    The contents of file "$calls" should be blank
    The value "$(budget_now)" should eq 0
  End

  It "checks the explicit candidate on its own network port"
    KB_SWITCHOVER_CANDIDATE_NAME=a-2
    KB_SWITCHOVER_CANDIDATE_FQDN=a-2.svc
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
    The contents of file "$calls" should not include "192.0.2.1 6379"
  End

  Context "explicit candidate visibility on another primary"
    use_explicit_candidate() {
      KB_SWITCHOVER_CANDIDATE_NAME=a-2
      KB_SWITCHOVER_CANDIDATE_FQDN=a-2.svc
      primary_row=${primary_row/0-16383/0-8191}
    }
    BeforeEach 'use_explicit_candidate'

    It "stops immediately when the retry cannot fit another CLI call"
      scenario=absent
      action_budget=4
      When call cluster_switchover
      The status should eq 1
      The stderr should include "action budget exhausted"
      The value "$(grep -c '192.0.2.3 9003 CLUSTER NODES' "$calls")" should eq 1
      The value "$(grep -c 'sleep 2' "$calls")" should eq 1
      The contents of file "$calls" should not include FAILOVER
    End

    It "does not sleep two seconds outside the action budget"
      scenario=absent
      action_budget=3
      probe_cost=2
      When call cluster_switchover
      The status should eq 1
      The stderr should include "action budget exhausted"
      The contents of file "$calls" should not include "sleep 2"
      The contents of file "$calls" should not include FAILOVER
    End

    It "issues FAILOVER when the second probe finds the candidate"
      scenario=delayed
      When call cluster_switchover
      The status should be success
      The stderr should be blank
      The value "$(grep -c '192.0.2.3 9003 CLUSTER NODES' "$calls")" should eq 2
      The value "$(grep -c 'sleep 2' "$calls")" should eq 1
      The contents of file "$calls" should not include "192.0.2.1 6379"
      The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
    End

    It "stops after three failed probes without issuing FAILOVER"
      scenario=absent
      When call cluster_switchover
      The status should eq 1
      The stderr should include "Cannot confirm candidate a-2 on primary 192.0.2.3:9003"
      The value "$(grep -c '192.0.2.3 9003 CLUSTER NODES' "$calls")" should eq 3
      The value "$(grep -c 'sleep 2' "$calls")" should eq 2
      The contents of file "$calls" should not include "192.0.2.1 6379"
      The contents of file "$calls" should not include FAILOVER
    End
  End

  It "requires OK from explicit candidate failovers too"
    scenario=non_ok
    KB_SWITCHOVER_CANDIDATE_NAME=a-2
    KB_SWITCHOVER_CANDIDATE_FQDN=a-2.svc
    When call cluster_switchover
    The status should eq 1
    The stderr should not be blank
    The contents of file "$calls" should include "a-2.svc 7002 CLUSTER FAILOVER"
  End

  It "replays a promoted candidate without failover"
    scenario=promoted
    KB_SWITCHOVER_CANDIDATE_NAME=a-2
    KB_SWITCHOVER_CANDIDATE_FQDN=a-2.svc
    When call cluster_switchover
    The status should be success
    The contents of file "$calls" should not include FAILOVER
  End
End
