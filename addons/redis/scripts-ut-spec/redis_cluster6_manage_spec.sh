# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster6_manage_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster6 Manage Script Tests"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster6-manage.sh

  init() {
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file
  }
  AfterAll 'cleanup'

  Describe "Redis 5/6 announce addresses"
    It "resolves the actual pod IP in default mode"
      redis_config_get() {
        [[ $1 == redis-shard-a-1.svc && $2 == 6380 && $4 == "config get cluster-announce-ip" ]] || return 1
        printf 'cluster-announce-ip\n10.0.0.2\n'
      }
      SERVICE_PORT=6380
      When call get_pod_announce_endpoint redis-shard-a-1.svc
      The status should be success
      The output should eq "10.0.0.2:6380"
    End

    It "rejects an unavailable announce IP"
      redis_config_get() { return 1; }
      When call get_pod_announce_endpoint redis-shard-a-1.svc
      The status should eq 1
      The output should be blank
    End
  End

  Describe "release-1.0 scale-in"
    setup_scale_in() {
      SERVICE_PORT=6379
      CURRENT_SHARD_COMPONENT_NAME=r-a CURRENT_SHARD_COMPONENT_SHORT_NAME=a
      KB_CLUSTER_COMPONENT_IS_SCALING_IN=true
      KB_CLUSTER_COMPONENT_LIST="r-a,r-b,r-c,r-d"
      KB_CLUSTER_COMPONENT_DELETING_LIST="r-c"
      KB_CLUSTER_COMPONENT_UNDELETED_LIST="r-a,r-b,r-d"
      KB_CLUSTER_POD_NAME_LIST="r-d-0,r-a-0,r-c-0,r-b-0"
      KB_CLUSTER_POD_IP_LIST="10.0.0.4,10.0.0.1,10.0.0.3,10.0.0.2"
      KB_CLUSTER_POD_HOST_IP_LIST="192.0.2.4,192.0.2.1,192.0.2.3,192.0.2.2"
      KB_CLUSTER_COMPONENT_POD_NAME_LIST="r-a-0"
      KB_CLUSTER_COMPONENT_POD_IP_LIST="10.0.0.1"
      KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST="192.0.2.1"
      unset ALL_SHARDS_COMPONENT_SHORT_NAMES
      init_environment
    }
    Before 'setup_scale_in'

    forget_fail_node_when_cluster_is_ok() { echo "forget $*"; }
    check_slots_covered() { [[ $1 == 10.0.0.4:6379 && $2 == 6379 ]]; }
    get_cluster_nodes_info() { echo "node $1:$2@16379 myself,master - 0 0 1 connected 0-5460"; }
    get_current_comp_nodes_for_scale_in() { echo "lookup $*"; }
    scale_in_shard_rebalance_to_zero() { echo "unexpected rebalance"; }
    scale_in_shard_del_node() { echo "unexpected del-node"; }

    It "skips preTerminate when the scaling-in gate is absent"
      unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
      When call scale_in_redis_cluster_shard
      The status should eq 0
      The output should include "skip scaling in"
      The output should not include "forget"
    End

    It "preserves the built-in IP order and rejects fewer than three surviving shards"
      When call scale_in_redis_cluster_shard
      The status should eq 1
      The output should include "forget 127.0.0.1 6379"
      The output should include "other_undeleted_component_pod_names: r-d-0 r-b-0"
      The output should include "other_undeleted_component_nodes: 10.0.0.4:6379 10.0.0.2:6379"
      The output should include "lookup 10.0.0.4 6379"
      The output should not include "unexpected"
      The stderr should include "less than 3 after scaling in"
    End
  End
End
