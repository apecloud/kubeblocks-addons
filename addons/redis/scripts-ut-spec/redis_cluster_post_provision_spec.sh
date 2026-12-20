# shellcheck shell=bash
# shellcheck disable=SC2034,SC1090
# Exercise both entry points with real INFO/NODES parsing and a call log shared
# by subprocesses (including sync_acl).
if ! validate_shell_type_and_version "bash" 5 &>/dev/null; then
  echo "redis_cluster_post_provision_spec.sh requires Bash 5"
  exit 0
fi

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis Cluster postProvision"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh

  cleanup() { rm -f "$common_library_file"; }
  AfterAll 'cleanup'

  clear_shard_fqdns() {
    unset ALL_SHARDS_POD_FQDN_LIST_2PK ALL_SHARDS_POD_FQDN_LIST_7M8 ALL_SHARDS_POD_FQDN_LIST_HS4
    unset ALL_SHARDS_POD_FQDN_LIST_STL ALL_SHARDS_POD_FQDN_LIST_XQ9
  }
  After 'clear_shard_fqdns'

  setup_cluster() {
    clear_shard_fqdns
    calls="$SHELLSPEC_TMPBASE/cluster-writes"
    reads="$SHELLSPEC_TMPBASE/cluster-reads"
    : > "$calls"
    : > "$reads"
    CLUSTER_NAME=r SERVICE_PORT=6379
    CURRENT_SHARD_COMPONENT_SHORT_NAME=2pk
    CURRENT_SHARD_COMPONENT_NAME=r-2pk
    CURRENT_SHARD_POD_FQDN_LIST=r-2pk-1.svc,r-2pk-0.svc
    ALL_SHARDS_COMPONENT_SHORT_NAMES="hs4:hs4,2pk:2pk,7m8:7m8"
    export ALL_SHARDS_POD_FQDN_LIST_2PK="$CURRENT_SHARD_POD_FQDN_LIST"
    export ALL_SHARDS_POD_FQDN_LIST_7M8=r-7m8-1.svc,r-7m8-0.svc
    export ALL_SHARDS_POD_FQDN_LIST_HS4=r-hs4-1.svc,r-hs4-0.svc
    declare -gA views=() ids=() ips=() replies=() statuses=()
    local n=0 pod
    for pod in r-2pk-0 r-2pk-1 r-7m8-0 r-7m8-1 r-hs4-0 r-hs4-1 r-stl-0 r-xq9-0 r-2pk-2; do
      n=$((n + 1))
      printf -v "ids[$pod]" '%040x' "$n"
      ips[$pod]="10.0.0.$n"
    done
    mid=${ids[r-2pk-0]}
    sid=${ids[r-2pk-1]}
    old_id=${ids[r-7m8-0]}
    members="$mid $sid ${ids[r-2pk-2]}"
    donors=""
    acl_result=0 write_result=0 check_result=stable after_check=stable
    post_view="" confirm_replica=true
    unset SERVICE_VERSION REDIS_DEFAULT_PASSWORD REDIS_CLI_TLS_CMD ALL_SHARDS_ADVERTISED_PORT CURRENT_SHARD_ADVERTISED_PORT
    unset ALL_SHARDS_LB_ADVERTISED_PORT CURRENT_SHARD_LB_ADVERTISED_PORT
    unset ALL_SHARDS_LB_ADVERTISED_HOST REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT REDIS_CLUSTER_HOST_NETWORK_PORT
  }
  Before 'setup_cluster'

  timeout() {
    shift
    "$@"
  }

  redis-cli() {
    local host pod id kind value open state=ok known=6 assigned=16384 size=3 epoch=5
    local role=master master=- slots="" addr member
    if [[ "$*" == *"--cluster check"* ]]; then
      echo "check $*" >> "$reads"
      echo "[OK] All 16384 slots covered."
      if [[ "$check_result" != stable ]]; then
        echo "[WARNING] Node has slots in migrating state" >&2
      fi
      return 0
    fi
    local port password="" tls=""
    while (( $# )); do
      case "$1" in
        -h) host=$2; shift 2 ;;
        -p) port=$2; shift 2 ;;
        -a) password=$2; echo "Warning: Using a password" >&2; shift 2 ;;
        --tls|--insecure) tls+="${tls:+ }$1"; shift ;;
        *) break ;;
      esac
    done
    [[ $password == "$REDIS_DEFAULT_PASSWORD" && $tls == "$REDIS_CLI_TLS_CMD" ]] || return 2
    pod=${host%%.*}
    id=${ids[$pod]}
    [[ -n "$id" ]] || return 2
    read -r kind value open <<< "${views[$pod]:-fresh}"
    if [[ -s "$calls.replica" ]]; then
      read -r replica_host new_master < "$calls.replica"
      if [[ "$host" == "$replica_host" ]]; then kind=slave value=$new_master; fi
    fi
    case "$kind" in
      unknown) return 1 ;;
      empty_state) state="" ;;
      fresh) state=fail known=1 assigned=0 size=0 epoch=0 ;;
      dirty) state=fail known=1 assigned=8172 size=1 epoch=1 ;;
      forming) state=fail known=2 assigned=0 size=0 ;;
      slave|pending) role=slave master=$value; if [[ $kind == pending ]]; then state=fail; fi ;;
      master) if (( value > 0 )); then slots="0-$((value - 1))"; fi ;;
      *) return 2 ;;
    esac
    case "$open" in
      fail) state=fail ;;
      imp) slots+=" [1-<-$old_id]" ;;
      mig) slots+=" [1->-$old_id]" ;;
    esac
    case "$*" in
      "cluster info")
        echo "info $host $port" >> "$reads"
        printf 'cluster_state:%s\r\ncluster_known_nodes:%s\r\ncluster_slots_assigned:%s\r\ncluster_size:%s\r\ncluster_current_epoch:%s\r\n' \
          "$state" "$known" "$assigned" "$size" "$epoch"
        ;;
      "cluster nodes")
        addr="${ips[$pod]}:30001@40001"
        if [[ -z "$variant" ]]; then addr+=",$host"; fi
        echo "$id $addr myself,$role $master 0 0 1 connected $slots"
        if (( known > 1 )); then
          for member in $members; do
            if [[ $member != "$id" ]]; then
              echo "$member 192.0.2.10:6379@16379 master - 0 0 1 connected"
            fi
          done
          printf '%s\n' "$donors"
        fi
        ;;
      "cluster replicate "*)
        echo "replicate $host $3" >> "$calls"
        [[ $write_result == 0 ]] || return 1
        if [[ $confirm_replica == true ]]; then echo "$host $3" > "$calls.replica"; fi
        echo OK
        ;;
      dbsize)
        echo "dbsize $host $port" >> "$reads"
        printf '%s\r\n' "${replies[$pod:dbsize]-0}"
        return "${statuses[$pod:dbsize]:-0}"
        ;;
      "ACL "*)
        local op=${2^^} reply=OK
        echo "$op $host" >> "$calls"
        case "$op" in
          LIST) reply=$'user default on ~* +@all\r\nuser app on #rule-marker ~* &* +get' ;;
          SETUSER)
            if [[ $# != 8 || "$*" != 'ACL SETUSER app on #rule-marker ~* &* +get' ]]; then
              echo "unexpected ACL arguments" >> "$calls"
              return 2
            fi
            ;;
          SAVE) ;;
          *) return 2 ;;
        esac
        printf '%s\r\n' "${replies[$pod:$op]-$reply}"
        return "${statuses[$pod:$op]:-0}"
        ;;
      *) echo "unexpected $*" >> "$calls"; return 2 ;;
    esac
  }

  source_manage() {
    local __SOURCED__=1
    variant=${1/7/}
    source "../redis-cluster-scripts/redis-cluster${variant}-manage.sh"
    ut_mode=true
    init_environment
  }

  load_manage() {
    source_manage "$1"
    rm -f "$calls.replica"
    redis_config_get() {
      [[ -n "${ips[${1%%.*}]}" && $2 == "${want_port:-6379}" ]] || return 1
      printf 'cluster-announce-ip\n%s\n' "${ips[${1%%.*}]}"
    }
    if [[ $acl_result != real ]]; then
      sync_acl_for_redis_cluster_shard() {
        echo acl >> "$calls"
        if [[ $acl_result == exit ]]; then exit 1; fi
        return "$acl_result"
      }
    fi
    forget_fail_node_when_cluster_is_ok() { echo "forget $*" >> "$calls"; }
    fix_cluster_slots() { echo fix >> "$calls"; return 1; }
    create_redis_cluster() { echo "create $*" >> "$calls"; return "$write_result"; }
    scale_out_shard_primary_join_cluster() { echo "join $*" >> "$calls"; return "$write_result"; }
    secondary_replicated_to_primary() {
      echo "attach $*" >> "$calls"
      [[ $write_result == 0 ]] || return 1
      if [[ $confirm_replica == true ]]; then views[$replica_pod]="slave $3"; fi
      return 0
    }
    scale_out_shard_reshard() {
      echo "reshard $*" >> "$calls"
      [[ $write_result == 0 ]] || return 1
      local target_pod
      for target_pod in "${!ids[@]}"; do
        if [[ ${ids[$target_pod]} == "$2" ]]; then views[$target_pod]="$post_view"; fi
      done
      check_result="$after_check"
    }
  }

  run_round() {
    load_manage "$1"
    initialize_or_scale_out_redis_cluster 2>&1
  }

  endpoint() {
    load_manage "$1"
    get_pod_announce_endpoint "$2"
  }

  five_shards() {
    ALL_SHARDS_COMPONENT_SHORT_NAMES+=",xq9:xq9,stl:stl"
    export ALL_SHARDS_POD_FQDN_LIST_XQ9=r-xq9-0.svc
    export ALL_SHARDS_POD_FQDN_LIST_STL=r-stl-0.svc
    views[r-2pk-0]="master 0"
    views[r-2pk-1]="slave $mid"
    views[r-7m8-0]="master 5461"
    views[r-hs4-0]="master 5461"
    views[r-stl-0]="master 5462"
    donors="${ids[r-hs4-0]} host master - 0 0 1 connected 0-4999
$old_id host master - 0 0 1 connected 5000-10460"
    post_view="master 2185"
  }

  Context "unconfirmed primary DBSIZE"
    Parameters:dynamic
      for entry in 7 6; do
        %data "$entry" 124 0
        %data "$entry" 0 ''
        %data "$entry" 0 'NOAUTH Authentication required'
        %data "$entry" 0 '08'
      done
    End
    It "Redis $1 waits on DBSIZE rc=$2 reply='$3' without creating"
      statuses[r-7m8-0:dbsize]=$2
      replies[r-7m8-0:dbsize]=$3
      When call run_round "$1"
      The status should eq 1
      The output should include "step=3 action=wait"
      The output should include "dbsize"
      The contents of file "$calls" should be blank
    End
  End

  Context "ACL sync through the real join condition"
    setup_acl() {
      acl_result=real members="$old_id"
      views[r-7m8-0]="master 5461"
    }
    Before 'setup_acl'

    Context "no usable ACL source"
      Parameters:dynamic
        for entry in 7 6; do
          %data "$entry" 42 'user default on ~* +@all' transport
          %data "$entry" 0 '' empty
          %data "$entry" 0 'NOAUTH Authentication required' NOAUTH
          %data "$entry" 0 '(error) LOADING' LOADING
          %data "$entry" 0 $'user app on #rule-marker ~* &* +get\nERR truncated' partial
        done
      End
      It "Redis $1 blocks join on ACL LIST failure ($4, rc=$2)"
        SERVICE_VERSION="$1.0.0"
        statuses[r-7m8-0:LIST]=$2
        replies[r-7m8-0:LIST]=$3
        When call run_round "$1"
        The status should eq 1
        The output should include "step=2 action=wait reason=acl_failed"
        The contents of file "$calls" should eq "LIST r-7m8-0.svc"
      End
    End

    Context "write failures"
      Parameters:dynamic
        for entry in 7 6; do
          %data "$entry" SETUSER 1 OK
          %data "$entry" SETUSER 0 'ERR user rejected'
          %data "$entry" SAVE 1 OK
          %data "$entry" SAVE 0 'NOAUTH Authentication required'
        done
      End
      It "Redis $1 stops at the first ACL $2 failure (rc=$3) without forgetting or joining"
        SERVICE_VERSION="$1.0.0"
        statuses[r-2pk-1:$2]=$3
        replies[r-2pk-1:$2]=$4
        expected=$'LIST r-7m8-0.svc\nSETUSER r-2pk-1.svc'
        if [[ $2 == SAVE ]]; then expected+=$'\nSAVE r-2pk-1.svc'; fi
        When call run_round "$1"
        The status should eq 1
        The output should include "step=2 action=wait reason=acl_failed"
        The contents of file "$calls" should eq "$expected"
      End
    End

    It "skips ACL for Redis 5.0.12 on the legacy entry point"
      SERVICE_VERSION=5.0.12
      replies[r-7m8-0:LIST]='ERR unknown command'
      When call run_round 6
      The status should eq 1
      The output should include "action=join"
      The contents of file "$calls" should eq $'forget 10.0.0.3 30001\njoin 10.0.0.1:6379 10.0.0.3:30001'
    End

    Parameters
      '7' '7/8' 'r-2pk-0.svc'
      '6' '5/6' '10.0.0.1'
    End

    traced_join() (
      load_manage "$1"
      ut_mode=false REDIS_DEFAULT_PASSWORD=masked-test-password REDIS_CLI_TLS_CMD="--tls --insecure"
      shopt -s nullglob
      set -x
      initialize_or_scale_out_redis_cluster
    )

    It "Redis $2 blocks join if the second local pod cannot persist ACLs even without SERVICE_VERSION"
      unset SERVICE_VERSION
      replies[r-2pk-0:SAVE]='ERR rule-marker'
      When run traced_join "$1"
      The status should eq 1
      The output should include "reason=acl_failed"
      The output should not include "rule-marker"
      The stderr should include "ACL SAVE failed on r-2pk-0.svc"
      The stderr should not include "masked-test-password"
      The stderr should not include "rule-marker"
      The contents of file "$calls" should eq $'LIST r-7m8-0.svc\nSETUSER r-2pk-1.svc\nSAVE r-2pk-1.svc\nSETUSER r-2pk-0.svc\nSAVE r-2pk-0.svc'
    End

    It "Redis $2 skips local, empty-state and failed pods and retries LIST on the next healthy donor"
      views[r-hs4-1]=empty_state views[r-hs4-0]="master 5461"
      replies[r-7m8-0:LIST]='ERR unavailable'
      replies[r-hs4-0:LIST]='user default on ~* +@all'
      expected=$'LIST r-7m8-0.svc\nLIST r-hs4-0.svc'
      if [[ $1 == 6 ]]; then expected+=$'\nforget 10.0.0.3 30001'; fi
      expected+=$'\n'"join $3:6379 10.0.0.3:30001"
      expected_reads=$'info r-2pk-0.svc 6379\ninfo r-2pk-1.svc 6379\ninfo r-7m8-0.svc 6379'
      expected_reads+=$'\ninfo r-7m8-1.svc 6379\ninfo r-7m8-0.svc 6379\ninfo r-hs4-1.svc 6379\ninfo r-hs4-0.svc 6379'
      When call run_round "$1"
      The status should eq 1
      The output should include "action=join"
      The contents of file "$calls" should eq "$expected"
      The contents of file "$reads" should eq "$expected_reads"
    End

    It "Redis $2 copies literal ACL flags to both pods before joining and masks credentials under xtrace"
      expected=$'LIST r-7m8-0.svc\nSETUSER r-2pk-1.svc\nSAVE r-2pk-1.svc\nSETUSER r-2pk-0.svc\nSAVE r-2pk-0.svc'
      if [[ $1 == 6 ]]; then expected+=$'\nforget 10.0.0.3 30001'; fi
      expected+=$'\n'"join $3:6379 10.0.0.3:30001"
      When run traced_join "$1"
      The status should eq 1
      The output should include "action=join"
      The output should not include "rule-marker"
      The output should not include "masked-test-password"
      The stderr should include "Warning: Using a password"
      The stderr should include "sync_acl_for_redis_cluster_shard"
      The stderr should not include "masked-test-password"
      The stderr should not include "rule-marker"
      The contents of file "$calls" should eq "$expected"
    End
  End

  # Exercise the real ACL helper separately from the state machine's write log.
  sync_acl_tls() (
    REDIS_DEFAULT_PASSWORD=$2 REDIS_CLI_TLS_CMD="--tls --insecure"
    SERVICE_PORT=1100 REDIS_CLUSTER_HOST_NETWORK_PORT=1100
    # Skip local pods and the first remote shard (7m8), whose hostNetwork port is missing.
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="2pk:1100,hs4:1102"
    source_manage "$1"
    get_cluster_info_with_retry() {
      echo "info $*" >> "$reads"
      echo "cluster_state:ok"
    }
    redis-cli() {
      echo "$*" >> "$calls"
      if [[ "$*" == *"ACL LIST" ]]; then
        printf 'user default on\nuser app on +get\n'
      else
        echo OK
      fi
    }
    sync_acl_for_redis_cluster_shard
  )

  expected_acl_calls() {
    local args="--tls --insecure$1"
    echo "$args -h r-hs4-1.svc -p 1102 ACL LIST"
    for pod in r-2pk-1.svc r-2pk-0.svc; do
      echo "$args -h $pod -p 1100 ACL SETUSER app on +get"
      echo "$args -h $pod -p 1100 ACL SAVE"
    done
  }

  Parameters
    '7' '7/8' 'r-2pk-0.svc' 'r-2pk-1.svc'
    '6' '5/6' '10.0.0.1' '10.0.0.2'
  End

  It "Redis $2 keeps the built-in scale-in arrays intact during postProvision"
    check_builtin_lists() {
      KB_CLUSTER_POD_NAME_LIST="r-hs4-0,r-7m8-0,r-2pk-0"
      KB_CLUSTER_POD_IP_LIST="10.0.0.5,10.0.0.3,10.0.0.1"
      KB_CLUSTER_POD_HOST_IP_LIST="192.0.2.5,192.0.2.3,192.0.2.1"
      KB_CLUSTER_COMPONENT_LIST="r-hs4,r-7m8,r-2pk"
      KB_CLUSTER_POD_FQDN_LIST="pre-terminate-only.svc"
      local previous
      previous=$(declare -p "${!KB_CLUSTER_@}")
      run_round "$1" || [[ $? == 1 ]] || return 1
      [[ $(declare -p "${!KB_CLUSTER_@}") == "$previous" ]]
    }
    When call check_builtin_lists "$1"
    The status should eq 0
    The output should include "action=create"
    The contents of file "$reads" should not include "pre-terminate-only"
  End

  It "Redis $2 sends TLS and authentication on ACL reads and writes via pod FQDNs"
    expected=$(expected_acl_calls " -a test-password")
    When call sync_acl_tls "$1" test-password
    The status should eq 0
    The output should be blank
    The contents of file "$reads" should eq "info r-hs4-1.svc 1102"
    The contents of file "$calls" should eq "$expected"
  End

  It "Redis $2 keeps TLS on passwordless ACL reads and writes"
    expected=$(expected_acl_calls "")
    When call sync_acl_tls "$1" ""
    The status should eq 0
    The output should be blank
    The contents of file "$reads" should eq "info r-hs4-1.svc 1102"
    The contents of file "$calls" should eq "$expected"
  End

  It "Redis $2 checks DBSIZE only on the selected primaries before creating and defers replicas"
    REDIS_DEFAULT_PASSWORD=test-password REDIS_CLI_TLS_CMD="--tls --insecure"
    replies[r-7m8-1:dbsize]=42
    expected="create $3:6379 r-7m8-0.svc:6379 r-hs4-0.svc:6379"
    if [[ $1 == 6 ]]; then expected="create $3:6379 10.0.0.3:6379 10.0.0.5:6379"; fi
    expected_reads=$'info r-2pk-0.svc 6379\ninfo r-2pk-1.svc 6379\ninfo r-7m8-0.svc 6379\ninfo r-7m8-1.svc 6379\ninfo r-hs4-0.svc 6379\ninfo r-hs4-1.svc 6379'
    expected_reads+=$'\ndbsize r-2pk-0.svc 6379\ndbsize r-7m8-0.svc 6379\ndbsize r-hs4-0.svc 6379'
    When call run_round "$1"
    The status should eq 1
    The output should include "decision-input: shards=2pk,7m8,hs4 self=2pk leader=2pk N=3 T=5461 L=5350"
    The output should include "action=create"
    The contents of file "$calls" should eq "$expected"
    The contents of file "$reads" should eq "$expected_reads"
  End

  It "Redis $2 refuses to bootstrap when the last fresh primary has data"
    replies[r-hs4-0:dbsize]=8
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=fail_closed"
    The output should include "r-hs4-0"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 reports a failed create without attempting any replicas"
    write_result=1
    When call run_round "$1"
    The status should eq 1
    The output should include "create_failed"
    The contents of file "$calls" should not include "attach"
  End

  It "Redis $2 lets only the leader create a fresh cluster"
    CURRENT_SHARD_COMPONENT_SHORT_NAME=7m8 CURRENT_SHARD_COMPONENT_NAME=r-7m8
    CURRENT_SHARD_POD_FQDN_LIST=r-7m8-0.svc,r-7m8-1.svc
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The output should include "fresh=6"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits before anchor selection for an empty local pod list"
    unset ALL_SHARDS_POD_FQDN_LIST_2PK
    views[r-7m8-0]="master 5461"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=wait"
    The contents of file "$reads" should be blank
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits when the local ACL target list is explicitly empty"
    CURRENT_SHARD_POD_FQDN_LIST=""
    views[r-7m8-0]="master 5461"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=wait"
    The contents of file "$reads" should be blank
    The contents of file "$calls" should be blank
  End

  It "Redis $2 clears the prior round's probe cache when the cluster finishes forming"
    two_rounds() {
      load_manage "$1"
      views[r-2pk-0]=forming
      initialize_or_scale_out_redis_cluster 2>&1 && return 1
      views[r-2pk-0]="master 5461" views[r-2pk-1]="slave $mid"
      initialize_or_scale_out_redis_cluster 2>&1
    }
    When call two_rounds "$1"
    The status should eq 0
    The output should include "step=1 action=wait"
    The output should include "step=1 action=done"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits on missing shard metadata"
    ALL_SHARDS_COMPONENT_SHORT_NAMES=""
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 requires at least three distinct shards"
    ALL_SHARDS_COMPONENT_SHORT_NAMES="2pk:2pk,7m8:7m8,7m8:7m8"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits if any shard has no pods"
    ALL_SHARDS_COMPONENT_SHORT_NAMES+=",stl:stl"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits for a delayed pod during restore"
    views[r-hs4-1]=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 refuses to recreate a partially formed cluster"
    views[r-7m8-0]=forming
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=fail_closed"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 refuses to create with a dirty remote node"
    views[r-hs4-0]=dirty
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=fail_closed"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits without writes if concurrent bootstrap already included our primary"
    CURRENT_SHARD_COMPONENT_SHORT_NAME=7m8 CURRENT_SHARD_COMPONENT_NAME=r-7m8
    CURRENT_SHARD_POD_FQDN_LIST=r-7m8-0.svc,r-7m8-1.svc
    views[r-2pk-0]="master 5461"
    members="$old_id"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=2 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 checks all local IDs even when only the second pod is visible to the anchor"
    views[r-7m8-1]="master 5461"
    members="$sid"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=2 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 joins through the second remote pod, even for the lexically first shard"
    members="$old_id"
    views[r-7m8-1]="master 5461"
    expected=acl
    if [[ $1 == 6 ]]; then expected+=$'\nforget 10.0.0.4 30001'; fi
    expected+=$'\n'"join $3:6379 10.0.0.4:30001"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=2 action=join"
    The contents of file "$calls" should eq "$expected"
    The contents of file "$reads" should not include "hs4"
  End

  It "Redis $2 blocks ACL and primary join when one local pod is unreachable"
    views[r-7m8-0]="master 5461"
    views[r-2pk-1]=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "step=2 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 rejects a missing anchor announce host"
    views[r-7m8-0]="master 5461"
    ips[r-7m8-0]=""
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 contains ACL exit and does not join or forget on failure"
    members="$old_id"
    acl_result="exit"
    views[r-hs4-1]="master 5461"
    When call run_round "$1"
    The status should eq 1
    The output should include "acl_failed"
    The contents of file "$calls" should eq acl
  End

  It "Redis $2 defers a failed add-node without attaching a replica"
    members="$old_id"
    write_result=1
    views[r-7m8-0]="master 5461"
    When call run_round "$1"
    The status should eq 1
    The output should include "join_failed"
    The contents of file "$calls" should not include "attach"
  End

  It "Redis $2 reports the dirty pod and stops even with a healthy master"
    views[r-2pk-0]="master 5461"
    views[r-2pk-1]=dirty
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=fail_closed"
    The output should include "r-2pk-1"
    The output should include "assigned=8172"
    The output should include "epoch=1"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits when only a healthy replica can be seen"
    views[r-2pk-0]=unknown
    views[r-2pk-1]="slave $mid"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=wait"
    The contents of file "$reads" should not include "7m8"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits on forming masters without entering the join step"
    views[r-2pk-0]=forming views[r-2pk-1]=forming
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=wait"
    The contents of file "$reads" should not include "7m8"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 refuses two slot owners"
    views[r-2pk-0]="master 5461" views[r-2pk-1]="master 3"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=fail_closed"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 checks all replicas for a foreign master before adding any fresh pod"
    export ALL_SHARDS_POD_FQDN_LIST_2PK+=",r-2pk-2.svc"
    CURRENT_SHARD_POD_FQDN_LIST+=",r-2pk-2.svc"
    views[r-2pk-0]="master 5461" views[r-2pk-2]="slave $old_id"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=1 action=fail_closed"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 leaves a pending replica alone"
    views[r-2pk-0]="master 5461" views[r-2pk-1]="pending $mid"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits when the local replica cannot be reached"
    views[r-2pk-0]="master 5461" views[r-2pk-1]=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 recognizes existing replicas by ID despite different addresses"
    views[r-2pk-0]="master 5350" views[r-2pk-1]="slave $mid"
    When call run_round "$1"
    The status should eq 0
    The output should include "step=1 action=done"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits if a reporting replica ID is absent from its master's view"
    views[r-2pk-0]="master 5461" views[r-2pk-1]="slave $mid"
    members="$mid $old_id"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 attaches only the local fresh replica on a non-leader"
    CURRENT_SHARD_COMPONENT_SHORT_NAME=7m8 CURRENT_SHARD_COMPONENT_NAME=r-7m8
    CURRENT_SHARD_POD_FQDN_LIST=r-7m8-0.svc,r-7m8-1.svc
    views[r-7m8-0]="master 5461"
    replica_pod=r-7m8-1
    replica_addr=r-7m8-1.svc
    if [[ $1 == 6 ]]; then replica_addr=10.0.0.4; fi
    When call run_round "$1"
    The status should eq 0
    The output should include "action=attach"
    The contents of file "$calls" should eq "attach $replica_addr:6379 10.0.0.3:30001 $old_id"
  End

  It "Redis $2 attaches ordinal zero to ordinal one after failover"
    views[r-2pk-1]="master 5461"
    replica_pod=r-2pk-0
    When call run_round "$1"
    The status should eq 0
    The output should include "action=done"
    The contents of file "$calls" should eq "attach $3:6379 10.0.0.2:30001 $sid"
  End

  It "Redis $2 does not issue a second add-node when confirmation never arrives"
    views[r-2pk-0]="master 5461"
    confirm_replica=false
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should eq "attach $4:6379 10.0.0.1:30001 $mid"
  End

  It "Redis $2 shares the remaining confirmation time between INFO and NODES after a slow poll"
    slow_confirmation() {
      load_manage "$1"
      views[r-2pk-1]="pending $mid"
      # Model six seconds elapsed between polls without sleeping in the suite.
      sleep_when_ut_mode_false() { SECONDS=$((SECONDS + 6)); }
      timeout() {
        echo "${*: -1} $1" >> "$calls"
        shift
        "$@"
      }
      confirm_shard_replica r-2pk-1.svc 6379 "$mid"
    }
    When call slow_confirmation "$1"
    The status should eq 1
    The contents of file "$calls" should eq $'info 1\nnodes 1'
  End

  It "Redis $2 never starts another probe once the ten-second replica deadline expires"
    expired_confirmation() {
      load_manage "$1"
      views[r-2pk-1]="slave $mid"
      sleep_when_ut_mode_false() { SECONDS=$((SECONDS + 10)); }
      confirm_shard_replica r-2pk-1.svc 6379 "$mid"
    }
    When call expired_confirmation "$1"
    The status should eq 1
    The contents of file "$reads" should be blank
  End

  It "Redis $2 stops on failed replica add-node"
    views[r-2pk-0]="master 0" write_result=1
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should eq "attach $4:6379 10.0.0.1:30001 $mid"
  End

  It "Redis $2 resumes a MEET with two zero-slot masters by replicating to the first"
    views[r-2pk-0]="master 0" views[r-2pk-1]="master 0"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=attach"
    The contents of file "$calls" should eq "replicate r-2pk-1.svc $mid"
  End

  It "Redis $2 prefers a zero-slot master already followed by a local replica"
    export ALL_SHARDS_POD_FQDN_LIST_2PK+=",r-2pk-2.svc"
    CURRENT_SHARD_POD_FQDN_LIST+=",r-2pk-2.svc"
    views[r-2pk-0]="master 0" views[r-2pk-1]="master 0" views[r-2pk-2]="slave $sid"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=attach"
    The contents of file "$calls" should eq "replicate r-2pk-0.svc $sid"
  End

  It "Redis $2 requires the extra master's ID in the anchor's view"
    members="$mid $old_id"
    views[r-2pk-0]="master 5461" views[r-2pk-1]="master 0"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 never converts an importing zero-slot master into a replica"
    views[r-2pk-0]="master 5461" views[r-2pk-1]="master 0 imp"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits on an importing primary even if it already has enough slots"
    views[r-2pk-0]="master 5461 imp"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 waits on a migrating primary before adding any replica"
    views[r-2pk-0]="master 0 mig"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 allows 2pk one reshard, leaving the largest donor at T"
    five_shards
    When call run_round "$1"
    The status should eq 1
    The output should include "T=3276 L=3209"
    The output should include "action=reshard"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 2185 $old_id"
  End

  It "Redis $2 stops exactly at L on a later donor and never resyncs ACL"
    five_shards
    views[r-2pk-0]="master 2185" post_view="master 3209"
    donors="${ids[r-hs4-0]} host master - 0 0 1 connected 0-5460
$old_id host master - 0 0 1 connected 5461-8736"
    When call run_round "$1"
    The status should eq 0
    The output should include "action=reshard"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 ${ids[r-hs4-0]}"
  End

  It "Redis $2 holds xq9 behind an unjoined 2pk"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]=fresh views[r-2pk-1]=fresh
    When call run_round "$1"
    The status should eq 1
    The output should include "Waiting for shard 2pk"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 holds xq9 behind a healthy zero-slot 2pk"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]="master 0"
    When call run_round "$1"
    The status should eq 1
    The output should include "Waiting for shard 2pk"
    The output should include "reason=queued"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 lets xq9 start after 2pk has slots despite a skewed old primary and picks the largest surplus"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]="master 3208" views[r-7m8-0]="master 1"
    views[r-hs4-0]="master 6500" views[r-stl-0]="master 6675"
    members="" post_view="master 3209"
    donors="$mid host master - 0 0 1 connected 0-3207
$old_id host master - 0 0 1 connected 3208
${ids[r-hs4-0]} host master - 0 0 1 connected 3209-9708
${ids[r-stl-0]} host master - 0 0 1 connected 9709-16383"
    When call run_round "$1"
    The status should eq 0
    The output should include "action=reshard"
    The contents of file "$calls" should eq "reshard 10.0.0.8:30001 ${ids[r-xq9-0]} 3209 ${ids[r-stl-0]}"
  End

  It "Redis $2 holds xq9 when no earlier primary is observable"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]=unknown views[r-2pk-1]=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 holds xq9 when only a healthy replica is visible in 2pk"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "Waiting for shard 2pk"
    The output should include "reason=queued"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 lets xq9 proceed once 2pk reaches L despite an unavailable earlier replica"
    five_shards
    CURRENT_SHARD_COMPONENT_SHORT_NAME=xq9 CURRENT_SHARD_COMPONENT_NAME=r-xq9
    CURRENT_SHARD_POD_FQDN_LIST=r-xq9-0.svc
    views[r-xq9-0]="master 0" views[r-2pk-0]="master 3209" views[r-7m8-1]=unknown
    donors+=$'\n'"$mid host master - 0 0 1 connected 11000-14208"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=reshard"
    The contents of file "$calls" should eq "reshard 10.0.0.8:30001 ${ids[r-xq9-0]} 2185 $old_id"
  End

  It "Redis $2 refuses to reshard when only other recipients at or below T remain"
    five_shards
    donors="${ids[r-xq9-0]} host master - 0 0 1 connected 0-3208
$old_id host master - 0 0 1 connected 3209-6484"
    When call run_round "$1"
    The status should eq 1
    The output should include "no_surplus_donor"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 defers an unstable cluster without calling fix"
    five_shards
    check_result=open
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 stops on redis-cli reshard failure"
    five_shards
    write_result=1
    When call run_round "$1"
    The status should eq 1
    The output should include "reshard_failed"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 2185 $old_id"
  End

  It "Redis $2 defers when the post-reshard probe fails"
    five_shards
    views[r-2pk-0]="master 2185" post_view=unknown
    When call run_round "$1"
    The status should eq 1
    The output should include "refresh_failed"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 $old_id"
  End

  It "Redis $2 rechecks cluster state after reshard"
    five_shards
    views[r-2pk-0]="master 2185" post_view="master 3209 fail"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 $old_id"
  End

  It "Redis $2 rechecks importing slots at L"
    five_shards
    views[r-2pk-0]="master 2185" post_view="master 3209 imp"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 $old_id"
  End

  It "Redis $2 catches a remote open slot after the receiver reaches L"
    five_shards
    views[r-2pk-0]="master 2185" post_view="master 3209" after_check=open
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 $old_id"
  End

  It "Redis $2 keeps waiting on the next round if a remote slot is still open at L"
    five_shards
    views[r-2pk-0]="master 2185" post_view="master 3209" after_check=open
    retry_after_reshard() {
      load_manage "$1"
      initialize_or_scale_out_redis_cluster 2>&1 && return 2
      initialize_or_scale_out_redis_cluster 2>&1
    }
    When call retry_after_reshard "$1"
    The status should eq 1
    The output should include "unstable_after_reshard"
    The output should not include "action=done"
    The contents of file "$calls" should eq "reshard 10.0.0.1:30001 $mid 1024 $old_id"
  End

  It "Redis $2 waits on a missing NodePort announce IP before syncing ACL"
    members="$old_id"
    views[r-hs4-0]="master 5461"
    ALL_SHARDS_ADVERTISED_PORT="2pk@svc-0:31000,svc-1:31001"
    ips[r-2pk-0]=""
    When call run_round "$1"
    The status should eq 1
    The output should include "missing_primary_address"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 resolves NodePort by exact remote shard and ordinal"
    ALL_SHARDS_ADVERTISED_PORT="7m@wrong-1:30000.7m8@svc-0:31000,svc-1:31001"
    When call endpoint "$1" r-7m8-1.svc
    The status should eq 0
    The output should eq "10.0.0.4:31001"
  End

  It "Redis $2 waits instead of creating remote primaries with this shard's NodePort"
    CURRENT_SHARD_ADVERTISED_PORT="r-2pk-svc-0:31000,r-2pk-svc-1:31001"
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 rejects a remote pod when only the local LoadBalancer mapping is available"
    CURRENT_SHARD_LB_ADVERTISED_PORT="r-2pk-lb-0:31000"
    ALL_SHARDS_LB_ADVERTISED_HOST="2pk@r-2pk-lb-0:lb.example.net"
    When call endpoint "$1" r-7m8-0.svc
    The status should eq 1
    The output should be blank
  End

  It "Redis $2 still resolves a local pod from the current shard's advertised ports"
    CURRENT_SHARD_ADVERTISED_PORT="r-2pk-svc-0:31000,r-2pk-svc-1:31001"
    When call endpoint "$1" r-2pk-1.svc
    The status should eq 0
    The output should eq "10.0.0.2:31001"
  End

  It "Redis $2 refuses to create with a missing advertised shard"
    ALL_SHARDS_ADVERTISED_PORT="2pk@svc-0:32001.7m8@svc-0:32002.hs4x@svc-0:32003"
    When call run_round "$1"
    The status should eq 1
    The output should include "action=wait"
    The contents of file "$calls" should be blank
  End

  It "Redis $2 rejects missing advertised ordinals"
    ALL_SHARDS_ADVERTISED_PORT="7m8@svc-0:31000"
    When call endpoint "$1" r-7m8-1.svc
    The status should eq 1
    The output should be blank
  End

  It "Redis $2 reads a LoadBalancer address before requesting the announce IP"
    ALL_SHARDS_ADVERTISED_PORT="7m8@svc-1:31001"
    ALL_SHARDS_LB_ADVERTISED_HOST="7m8@svc-1:lb.example.net"
    ips[r-7m8-1]=""
    When call endpoint "$1" r-7m8-1.svc
    The status should eq 0
    The output should eq "lb.example.net:6379"
  End

  It "Redis $2 waits when the combined hostNetwork port list omits a shard"
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="2pk:1100,hs4:1102"
    REDIS_CLUSTER_HOST_NETWORK_PORT=1100 want_port=1100
    When call run_round "$1"
    The status should eq 1
    The output should include "step=3 action=wait"
    The contents of file "$calls" should be blank
    The contents of file "$reads" should not include "7m8"
  End

  It "Redis $2 resolves local hostNetwork IP and port without the combined port list"
    REDIS_CLUSTER_HOST_NETWORK_PORT=1100 want_port=1100
    When call endpoint "$1" r-2pk-0.svc
    The status should eq 0
    The output should eq "10.0.0.1:1100"
  End

  It "Redis $2 uses a remote hostNetwork port for both config and announce"
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="2pk:1100,7m8:1101"
    REDIS_CLUSTER_HOST_NETWORK_PORT=1100 want_port=1101
    When call endpoint "$1" r-7m8-1.svc
    The status should eq 0
    The output should eq "10.0.0.4:1101"
  End
End
