# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster_manage_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster Manage Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster-manage.sh

  init() {
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "init_other_components_and_pods_info()"
    It "initializes other components and pods info correctly"
      export KB_CLUSTER_COMPONENT_LIST="component1,component2,component3"
      export KB_CLUSTER_COMPONENT_DELETING_LIST="component2"
      export KB_CLUSTER_COMPONENT_UNDELETED_LIST="component1,component3"
      export KB_CLUSTER_POD_IP_LIST="10.0.0.1,10.0.0.2,10.0.0.3,10.0.0.4"
      export KB_CLUSTER_POD_NAME_LIST="component1-0,component2-0,component3-0,component3-1"
      export CLUSTER_NAMESPACE="kb-system"
      export CLUSTER_DOMAIN="cluster.local"
      export SERVICE_PORT="6379"

      When call init_other_components_and_pods_info "component1" "$KB_CLUSTER_POD_IP_LIST" "$KB_CLUSTER_POD_NAME_LIST" "$KB_CLUSTER_COMPONENT_LIST" "$KB_CLUSTER_COMPONENT_DELETING_LIST" "$KB_CLUSTER_COMPONENT_UNDELETED_LIST"
      The status should be success
      The output should include "other_components: component2 component3"
      The output should include "other_deleting_components: component2"
      The output should include "other_undeleted_components: component3"
      The output should include "other_undeleted_component_pod_ips: 10.0.0.3 10.0.0.4"
      The output should include "other_undeleted_component_pod_names: component3-0 component3-1"
      The output should include "other_undeleted_component_nodes: component3-0.component3-headless.kb-system.svc.cluster.local:6379 component3-1.component3-headless.kb-system.svc.cluster.local:6379"
    End
  End

  Describe "find_exist_available_node()"
    It "finds an available node from other undeleted components"
      check_slots_covered() { %text
        if [ "$1" = "node1:6379" ]; then
          return 0
        else
          return 1
        fi
      }
      get_cluster_nodes_info() { %text
        echo "node1 10.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5460"
      }
      export other_undeleted_component_nodes=("node1:6379" "node2:6379")
      export SERVICE_PORT="6379"
      When call find_exist_available_node
      The status should be success
      The output should eq "10.0.0.1:6379"
    End

    It "returns empty string when no available node found"
      check_slots_covered() { return 1; }
      get_cluster_nodes_info() { return 1; }
      export other_undeleted_component_nodes=("node1:6379" "node2:6379")
      export SERVICE_PORT="6379"
      When call find_exist_available_node
      The status should be success
      The output should be blank
    End
  End

  Describe "parse_host_ip_from_built_in_envs()"
    It "parses host IP from built-in environment variables"
      export KB_CLUSTER_POD_NAME_LIST="pod1,pod2,pod3"
      export KB_CLUSTER_POD_HOST_IP_LIST="10.0.0.1,10.0.0.2,10.0.0.3"
      When call parse_host_ip_from_built_in_envs "pod2" "$KB_CLUSTER_POD_NAME_LIST" "$KB_CLUSTER_POD_HOST_IP_LIST"
      The status should be success
      The output should eq "10.0.0.2"
    End

    It "exits with error when pod name not found"
      export KB_CLUSTER_POD_NAME_LIST="pod1,pod2,pod3"
      export KB_CLUSTER_POD_HOST_IP_LIST="10.0.0.1,10.0.0.2,10.0.0.3"
      When call parse_host_ip_from_built_in_envs "pod4" "$KB_CLUSTER_POD_NAME_LIST" "$KB_CLUSTER_POD_HOST_IP_LIST"
      The status should be failure
      The stderr should include "the given pod name pod4 not found"
    End
  End

  Describe "extract_pod_name_prefix()"
    It "extracts the prefix from the pod name"
      When call extract_pod_name_prefix "component1-0"
      The status should be success
      The output should eq "component1"
    End

    It "extracts the prefix from the pod name"
      When call extract_pod_name_prefix "component1-0-1"
      The status should be success
      The output should eq "component1-0"
    End
  End

  Describe "get_current_comp_nodes_for_scale_in()"
    Context "when cluster nodes info contains only one line"
      get_cluster_nodes_info() {
        cluster_nodes_info="4958e6dca033cd1b321922508553fab869a29d 10.42.0.227:6379@16379,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287"
        echo "$cluster_nodes_info"
      }
      It "returns early when cluster nodes info contains only one line"
        When call get_current_comp_nodes_for_scale_in "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc" "6379"
        The status should be success
        The stdout should include "Cluster nodes info contains only one line, returning..."
      End
    End

    Context "when using advertised ports"
      get_cluster_nodes_info() {
        cluster_nodes_info="4958e6dca033cd1b321922508553fab869a29d 10.42.0.227:31000@32000,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287"$'\n'"7381c6dca033cd1b321922508553fab869a29e 10.42.0.228:31001@32001,redis-shard-sxj-1.redis-shard-sxj-headless.default.svc slave 4958e6dca033cd1b321922508553fab869a29d 0 1711958289570 4 connected"
        echo "$cluster_nodes_info"
      }

      setup() {
        export CURRENT_SHARD_ADVERTISED_PORT="redis-shard-sxj-0:31000,redis-shard-sxj-1:31001"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-sxj"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-sxj-0,redis-shard-sxj-1"
        export current_comp_primary_node=()
        export current_comp_other_nodes=()
        export network_mode="advertised_svc"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_ADVERTISED_PORT
        unset CURRENT_SHARD_COMPONENT_NAME
        unset cluster_nodes_info
      }
      After "un_setup"

      It "parses current component nodes correctly when using advertised ports"
        When call get_current_comp_nodes_for_scale_in "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc" "6379"
        The status should be success
        The variable current_comp_primary_node should equal "10.42.0.227:31000"
        The variable current_comp_other_nodes should equal "10.42.0.228:31001"
        The stdout should include "current_comp_primary_node: 10.42.0.227:31000"
      End
    End

    Context "when not using advertised ports"
      get_cluster_nodes_info() {
        cluster_nodes_info="4958e6dca033cd1b321922508553fab869a29d 10.42.0.227:6379@16379,redis-shard-sxj-0.redis-shard-sxj-headless.default.svc master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287"$'\n'"7381c6dca033cd1b321922508553fab869a29e 10.42.0.228:6379@16379,redis-shard-sxj-1.redis-shard-sxj-headless.default.svc slave 4958e6dca033cd1b321922508553fab869a29d 0 1711958289570 4 connected"
        echo "$cluster_nodes_info"
      }
      setup() {
        unset CURRENT_SHARD_ADVERTISED_PORT
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-sxj"
        export SERVICE_PORT="6379"
        export current_comp_primary_node=()
        export current_comp_other_nodes=()
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_NAME
        unset SERVICE_PORT
        unset cluster_nodes_info
      }
      After "un_setup"

      It "parses current component nodes correctly when not using advertised ports"
        When call get_current_comp_nodes_for_scale_in "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc" "6379"
        The status should be success
        The variable current_comp_primary_node should equal "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc:6379"
        The variable current_comp_other_nodes should equal "redis-shard-sxj-1.redis-shard-sxj-headless.default.svc:6379"
        The stdout should include "current_comp_primary_node: redis-shard-sxj-0.redis-shard-sxj-headless.default.svc:6379"
      End
    End

    Context "when failed to get cluster nodes info"
      get_cluster_nodes_info() {
        return 1
      }

      It "returns error when failed to get cluster nodes info"
        When call get_current_comp_nodes_for_scale_in "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc" "6379"
        The status should be failure
        The stderr should include "Failed to get cluster nodes info in get_current_comp_nodes_for_scale_in"
      End
    End
  End

  Describe "get_pod_announce_endpoint()"
    It "uses the default FQDN without querying cluster-announce-ip"
      SERVICE_PORT=6380
      redis_config_get() { return 1; }
      When call get_pod_announce_endpoint r-shard-a-1.svc
      The output should eq "r-shard-a-1.svc:6380"
      The status should be success
    End

    It "supports the current shard advertised port when the combined list is missing"
      CURRENT_SHARD_COMPONENT_NAME=r-shard-a
      CURRENT_SHARD_ADVERTISED_PORT="r-shard-a-0:30001,r-shard-a-1:30002"
      redis_config_get() { echo "cluster-announce-ip"; echo "10.0.0.2"; }
      When call get_pod_announce_endpoint r-shard-a-1.svc
      The output should eq "10.0.0.2:30002"
      The status should be success
    End

    It "rejects an invalid pod ordinal"
      When call get_pod_announce_endpoint r-shard-a-xyz.svc
      The status should eq 1
    End
  End

  Describe "scale_in_redis_cluster_shard()"
    Context "when KB_CLUSTER_COMPONENT_IS_SCALING_IN env is not set"
      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN=""
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
      }
      After "un_setup"

      It "returns 0 when KB_CLUSTER_COMPONENT_IS_SCALING_IN env is not set"
        When call scale_in_redis_cluster_shard
        The status should be success
        The output should include "The KB_CLUSTER_COMPONENT_IS_SCALING_IN env is not set, skip scaling in"
      End
    End

    Context "when required environment variables are not set"
      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN="true"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME=""
        export KB_CLUSTER_POD_NAME_LIST=""
        export KB_CLUSTER_POD_HOST_IP_LIST=""
        export KB_CLUSTER_COMPONENT_POD_NAME_LIST=""
        export KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST=""
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_HOST_IP_LIST
        unset KB_CLUSTER_COMPONENT_POD_NAME_LIST
        unset KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST
      }
      After "un_setup"

      It "returns 1 when required environment variables are not set"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "Error: Required environment variable CURRENT_SHARD_COMPONENT_SHORT_NAME, KB_CLUSTER_POD_NAME_LIST, KB_CLUSTER_POD_HOST_IP_LIST, KB_CLUSTER_COMPONENT_POD_NAME_LIST and KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST are not set when scale in redis cluster shard"
      End
    End

    Context "when the number of shards in the cluster is less than 3 after scaling down"
      find_exist_available_node() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local:6379"
      }

      get_current_comp_nodes_for_scale_in() {
        current_comp_primary_node=("redis-shard-98x-0.namespace.svc.cluster.local:6379")
        current_comp_other_nodes=("redis-shard-98x-1.namespace.svc.cluster.local:6379")
      }

      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN="true"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0"
        export KB_CLUSTER_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5"
        export KB_CLUSTER_COMPONENT_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2"
        export KB_CLUSTER_POD_IP_LIST="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5"
        export KB_CLUSTER_COMPONENT_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl"
        export KB_CLUSTER_COMPONENT_DELETING_LIST=""
        export KB_CLUSTER_COMPONENT_UNDELETED_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl"
        export CLUSTER_NAMESPACE="kb-system"
        export CLUSTER_DOMAIN="cluster.local"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_HOST_IP_LIST
        unset KB_CLUSTER_COMPONENT_POD_NAME_LIST
        unset KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST
        unset KB_CLUSTER_POD_IP_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset KB_CLUSTER_COMPONENT_DELETING_LIST
        unset KB_CLUSTER_COMPONENT_UNDELETED_LIST
      }
      After "un_setup"

      It "returns 1 when the number of shards in the cluster is less than 3 after scaling down"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "The number of shards in the cluster is less than 3 after scaling in, please check."
        The stdout should include "other_undeleted_component_nodes: redis-shard-7hy-0.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-7hy-1.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-jwl-0.redis-shard-jwl-headless.kb-system.svc.cluster.local:6379"
      End
    End

    Context "when scaling in redis cluster shard successfully"
      find_exist_available_node() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local:6379"
      }

      get_current_comp_nodes_for_scale_in() {
        current_comp_primary_node=("redis-shard-98x-0.namespace.svc.cluster.local:6379")
        current_comp_other_nodes=("redis-shard-98x-1.namespace.svc.cluster.local:6379")
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      scale_in_shard_rebalance_to_zero() {
        return 0
      }

      scale_in_shard_del_node() {
        return 0
      }

      check_slots_covered() {
        return 0
      }

      forget_fail_node_when_cluster_is_ok() {
        return 0
      }

      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN="true"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1,redis-shard-kpl-0,redis-shard-kpl-1"
        export KB_CLUSTER_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6,10.42.0.7,10.42.0.8"
        export KB_CLUSTER_COMPONENT_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2"
        export KB_CLUSTER_POD_IP_LIST="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6,172.42.0.7,172.42.0.8"
        export KB_CLUSTER_COMPONENT_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export KB_CLUSTER_COMPONENT_DELETING_LIST=""
        export KB_CLUSTER_COMPONENT_UNDELETED_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_HOST_IP_LIST
        unset KB_CLUSTER_COMPONENT_POD_NAME_LIST
        unset KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST
        unset KB_CLUSTER_POD_IP_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset KB_CLUSTER_COMPONENT_DELETING_LIST
        unset KB_CLUSTER_COMPONENT_UNDELETED_LIST
      }
      After "un_setup"

      It "returns 0 when scaling in redis cluster shard successfully"
        When call scale_in_redis_cluster_shard
        The status should be success
        The output should include "Redis cluster scale in shard rebalance to zero successfully"
        The output should include "Redis cluster scale in shard delete node redis-shard-98x-0.namespace.svc.cluster.local:6379 successfully"
        The output should include "Redis cluster scale in shard delete node redis-shard-98x-1.namespace.svc.cluster.local:6379 successfully"
      End
    End

    Context "when failed to rebalance the cluster for the current component when scaling in"
      find_exist_available_node() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local:6379"
      }

      get_current_comp_nodes_for_scale_in() {
        current_comp_primary_node=("redis-shard-98x-0.namespace.svc.cluster.local:6379")
        current_comp_other_nodes=("redis-shard-98x-1.namespace.svc.cluster.local:6379")
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      scale_in_shard_rebalance_to_zero() {
        return 1
      }

      check_slots_covered() {
        return 0
      }

      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN="true"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1,redis-shard-kpl-0,redis-shard-kpl-1"
        export KB_CLUSTER_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6,10.42.0.7,10.42.0.8"
        export KB_CLUSTER_COMPONENT_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2"
        export KB_CLUSTER_POD_IP_LIST="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6,172.42.0.7,172.42.0.8"
        export KB_CLUSTER_COMPONENT_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export KB_CLUSTER_COMPONENT_DELETING_LIST=""
        export KB_CLUSTER_COMPONENT_UNDELETED_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export CLUSTER_NAMESPACE="kb-system"
        export CLUSTER_DOMAIN="cluster.local"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_HOST_IP_LIST
        unset KB_CLUSTER_COMPONENT_POD_NAME_LIST
        unset KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST
        unset KB_CLUSTER_POD_IP_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset KB_CLUSTER_COMPONENT_DELETING_LIST
        unset KB_CLUSTER_COMPONENT_UNDELETED_LIST
      }
      After "un_setup"

      It "returns 1 when failed to rebalance the cluster for the current component when scaling in"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "Failed to rebalance the cluster for the current component when scaling in"
        The stdout should include "other_undeleted_component_nodes: redis-shard-7hy-0.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-7hy-1.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-jwl-0.redis-shard-jwl-headless.kb-system.svc.cluster.local:6379 redis-shard-jwl-1.redis-shard-jwl-headless.kb-system.svc.cluster.local:6379 redis-shard-kpl-0.redis-shard-kpl-headless.kb-system.svc.cluster.local:6379 redis-shard-kpl-1.redis-shard-kpl-headless.kb-system.svc.cluster.local:6379"
      End
    End

    Context "when failed to delete the node from the cluster when scaling in"
      find_exist_available_node() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local:6379"
      }

      get_current_comp_nodes_for_scale_in() {
        current_comp_primary_node=("redis-shard-98x-0.namespace.svc.cluster.local:6379")
        current_comp_other_nodes=("redis-shard-98x-1.namespace.svc.cluster.local:6379")
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      scale_in_shard_rebalance_to_zero() {
        return 0
      }

      scale_in_shard_del_node() {
        return 1
      }

      check_slots_covered() {
        return 0
      }

      setup() {
        export KB_CLUSTER_COMPONENT_IS_SCALING_IN="true"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1,redis-shard-kpl-0,redis-shard-kpl-1"
        export KB_CLUSTER_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6,10.42.0.7,10.42.0.8"
        export KB_CLUSTER_COMPONENT_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST="10.42.0.1,10.42.0.2"
        export KB_CLUSTER_POD_IP_LIST="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6,172.42.0.7,172.42.0.8"
        export KB_CLUSTER_COMPONENT_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export KB_CLUSTER_COMPONENT_DELETING_LIST=""
        export KB_CLUSTER_COMPONENT_UNDELETED_LIST="redis-shard-98x,redis-shard-7hy,redis-shard-jwl,redis-shard-kpl"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_HOST_IP_LIST
        unset KB_CLUSTER_COMPONENT_POD_NAME_LIST
        unset KB_CLUSTER_COMPONENT_POD_HOST_IP_LIST
        unset KB_CLUSTER_POD_IP_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset KB_CLUSTER_COMPONENT_DELETING_LIST
        unset KB_CLUSTER_COMPONENT_UNDELETED_LIST
      }
      After "un_setup"

      It "returns 1 when failed to delete the node from the cluster when scaling in"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "Failed to delete the node redis-shard-98x-0.namespace.svc.cluster.local:6379 from the cluster when scaling in"
        The stdout should include "Redis cluster scale in shard rebalance to zero successfully"
      End
    End
  End
End
