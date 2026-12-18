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
      export KB_CLUSTER_POD_FQDN_LIST="component1-0.component1-headless.kb-system.svc.cluster.local,component2-0.component2-headless.kb-system.svc.cluster.local,component3-0.component3-headless.kb-system.svc.cluster.local,component3-1.component3-headless.kb-system.svc.cluster.local"
      export CLUSTER_NAMESPACE="kb-system"
      export CLUSTER_DOMAIN="cluster.local"
      export SERVICE_PORT="6379"

      When call init_other_components_and_pods_info "component1" "$KB_CLUSTER_POD_FQDN_LIST" "$KB_CLUSTER_COMPONENT_LIST"
      The status should be success
      The output should include "other_components: component2 component3"
      The output should include "other_component_pod_names: component2-0 component3-0 component3-1"
      The output should include "other_component_nodes: component2-0.component2-headless.kb-system.svc.cluster.local:6379 component3-0.component3-headless.kb-system.svc.cluster.local:6379 component3-1.component3-headless.kb-system.svc.cluster.local:6379"
    End
  End

  Describe "find_exist_available_node()"
    It "finds an available node from other  components"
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
      export other_component_nodes=("node1:6379" "node2:6379")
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
        export network_mode="advertised_svc"
        export current_comp_primary_node=()
        export current_comp_other_nodes=()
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

  Describe "init_current_comp_default_nodes_for_scale_out()"
    Context "when using advertised ports"
      min_lexicographical_order_pod() {
        echo "redis-shard-sxj-0"
      }

      redis_config_get() {
        echo $1 # for 2p
        case "$1" in
          "redis-shard-sxj-0")
            echo "10.42.0.1"
            ;;
          "redis-shard-sxj-1")
            echo "10.42.0.2"
            ;;
        esac
      }

      setup() {
        declare -gA scale_out_shard_default_primary_node
        declare -gA scale_out_shard_default_other_nodes
        export CURRENT_SHARD_POD_FQDN_LIST="redis-shard-sxj-0,redis-shard-sxj-1"
        export CURRENT_SHARD_ADVERTISED_PORT="redis-shard-sxj-0:31000,redis-shard-sxj-1:31001"
        export network_mode="advertised_svc"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "initializes default nodes correctly when using advertised ports"
        When call init_current_comp_default_nodes_for_scale_out
        The status should be success
        The variable scale_out_shard_default_primary_node['redis-shard-sxj-0'] should equal "10.42.0.1:31000"
        The variable scale_out_shard_default_other_nodes['redis-shard-sxj-1'] should equal "10.42.0.2:31001"
      End
    End

    Context "when not using advertised ports"
      min_lexicographical_order_pod() {
        echo "redis-shard-sxj-0"
      }

      get_target_pod_fqdn_from_pod_fqdn_vars() {
        case "$1" in
          "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local,redis-shard-sxj-1.redis-shard-sxj-headless.default.svc.cluster.local")
            case "$2" in
              "redis-shard-sxj-0")
                echo "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local"
                ;;
              "redis-shard-sxj-1")
                echo "redis-shard-sxj-1.redis-shard-sxj-headless.default.svc.cluster.local"
                ;;
            esac
            ;;
        esac
      }

      setup() {
        declare -gA scale_out_shard_default_primary_node
        declare -gA scale_out_shard_default_other_nodes
        export CURRENT_SHARD_POD_FQDN_LIST="redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local,redis-shard-sxj-1.redis-shard-sxj-headless.default.svc.cluster.local"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes default nodes correctly when not using advertised ports"
        When call init_current_comp_default_nodes_for_scale_out
        The status should be success
        The variable scale_out_shard_default_primary_node['redis-shard-sxj-0'] should equal "redis-shard-sxj-0.redis-shard-sxj-headless.default.svc.cluster.local:6379"
        The variable scale_out_shard_default_other_nodes['redis-shard-sxj-1'] should equal "redis-shard-sxj-1.redis-shard-sxj-headless.default.svc.cluster.local:6379"
      End
    End

    Context "when failed to get ordinal of min lexicographical pod"
      min_lexicographical_order_pod() {
        echo "redis-shard-sxj-0"
      }

      extract_obj_ordinal() {
        return 1
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-sxj-0,redis-shard-sxj-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "exits with error when failed to get ordinal of min lexicographical pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Failed to get the ordinal of the min lexicographical pod redis-shard-sxj-0 in init_current_comp_default_nodes_for_scale_out"
      End
    End

    Context "when failed to get host ip of pod"
      min_lexicographical_order_pod() {
        echo "redis-shard-sxj-0"
      }

      extract_obj_ordinal() {
        case "$1" in
          "redis-shard-sxj-0")
            echo "0"
            ;;
          "redis-shard-sxj-1")
            echo "1"
            ;;
        esac
      }

      redis_config_get() {
        echo $1
      }

      setup() {
        export CURRENT_SHARD_POD_FQDN_LIST="redis-shard-sxj-0,redis-shard-sxj-1"
        export CURRENT_SHARD_ADVERTISED_PORT="redis-shard-sxj-0:31000,redis-shard-sxj-1:31001"
        export network_mode="advertised_svc"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when failed to get host ip of pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Failed to get host ip of pod redis-shard-sxj-0"
      End
    End

    Context "when advertised port not found for pod"
      min_lexicographical_order_pod() {
        echo "redis-shard-sxj-0"
      }

      extract_obj_ordinal() {
        case "$1" in
          "redis-shard-sxj-0")
            echo "0"
            ;;
          "redis-shard-sxj-1")
            echo "1"
            ;;
        esac
      }

      redis_config_get() {
        echo $1
        case "$1" in
          "redis-shard-sxj-0")
            echo "10.42.0.1"
            ;;
          "redis-shard-sxj-1")
            echo "10.42.0.2"
            ;;
        esac
      }

      setup() {
        export CURRENT_SHARD_POD_FQDN_LIST="redis-shard-sxj-0,redis-shard-sxj-1"
        export CURRENT_SHARD_ADVERTISED_PORT="redis-shard-sxj-0:31000"
        export network_mode="advertised_svc"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when advertised port not found for pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Advertised port not found for pod redis-shard-sxj-1"
      End
    End

  End

  Describe "gen_initialize_redis_cluster_node()"
    redis_config_get() {
      echo $1
      case "$1" in
        "redis-shard-98x-0")
          echo "10.42.0.1"
          ;;
        "redis-shard-7hy-0")
          echo "10.42.0.3"
          ;;
        "redis-shard-jwl-0")
          echo "10.42.0.5"
          ;;
        "redis-shard-98x-1")
          echo "10.42.0.2"
          ;;
        "redis-shard-7hy-1")
          echo "10.42.0.4"
          ;;
        "redis-shard-jwl-1")
          echo "10.42.0.6"
          ;;
      esac
    }
    Context "when is_primary is true and using advertised ports"
      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@redis-shard-98x-redis-advertised-0:32024,redis-shard-98x-redis-advertised-1:31318.shard-7hy@redis-shard-7hy-redis-advertised-0:32025,redis-shard-7hy-redis-advertised-1:31319.shard-jwl@redis-shard-jwl-redis-advertised-0:32026,redis-shard-jwl-redis-advertised-1:31320"
        export network_mode="advertised_svc"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset ALL_SHARDS_ADVERTISED_PORT
        unset KB_CLUSTER_POD_NAME_LIST
      }
      After "un_setup"

      It "initializes primary nodes correctly when using advertised ports"
        When call gen_initialize_redis_cluster_node "true"
        The status should be success
        The variable initialize_redis_cluster_primary_nodes["redis-shard-98x-0"] should equal "10.42.0.1:32024"
        The variable initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"] should equal "10.42.0.3:32025"
        The variable initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"] should equal "10.42.0.5:32026"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-0"] should equal "10.42.0.1:32024"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-7hy-0"] should equal "10.42.0.3:32025"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-jwl-0"] should equal "10.42.0.5:32026"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-7hy-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-jwl-1"] should be blank
      End
    End

    Context "when is_primary is false and using advertised ports"
      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@redis-shard-98x-redis-advertised-0:32024,redis-shard-98x-redis-advertised-1:31318.shard-7hy@redis-shard-7hy-redis-advertised-0:32025,redis-shard-7hy-redis-advertised-1:31319.shard-jwl@redis-shard-jwl-redis-advertised-0:32026,redis-shard-jwl-redis-advertised-1:31320"
        export network_mode="advertised_svc"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset ALL_SHARDS_ADVERTISED_PORT
        unset KB_CLUSTER_POD_NAME_LIST
      }
      After "un_setup"

      It "initializes secondary nodes correctly when using advertised ports"
        When call gen_initialize_redis_cluster_node "false"
        The status should be success
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"] should equal "10.42.0.2:31318"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-7hy-1"] should equal "10.42.0.4:31319"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-jwl-1"] should equal "10.42.0.6:31320"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-1"] should equal "10.42.0.2:31318"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-7hy-1"] should equal "10.42.0.4:31319"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-jwl-1"] should equal "10.42.0.6:31320"
        The variable initialize_redis_cluster_primary_nodes['redis-shard-98x-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['redis-shard-7hy-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['redis-shard-jwl-0'] should be blank
      End
    End

    Context "when is_primary is true and not using advertised ports"
      get_all_shards_pod_fqdns() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local,redis-shard-98x-1.namespace.svc.cluster.local,redis-shard-7hy-0.namespace.svc.cluster.local,redis-shard-7hy-1.namespace.svc.cluster.local,redis-shard-jwl-0.namespace.svc.cluster.local,redis-shard-jwl-1.namespace.svc.cluster.local"
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0.namespace.svc.cluster.local,redis-shard-98x-1.namespace.svc.cluster.local,redis-shard-7hy-0.namespace.svc.cluster.local,redis-shard-7hy-1.namespace.svc.cluster.local,redis-shard-jwl-0.namespace.svc.cluster.local,redis-shard-jwl-1.namespace.svc.cluster.local"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_POD_NAME_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes primary nodes correctly when not using advertised ports"
        When call gen_initialize_redis_cluster_node "true"
        The status should be success
        The variable initialize_redis_cluster_primary_nodes["redis-shard-98x-0"] should equal "redis-shard-98x-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"] should equal "redis-shard-7hy-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"] should equal "redis-shard-jwl-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-0"] should equal "redis-shard-98x-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-7hy-0"] should equal "redis-shard-7hy-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-jwl-0"] should equal "redis-shard-jwl-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-7hy-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-jwl-1"] should be blank
      End
    End

    Context "when is_primary is false and not using advertised ports"
      get_all_shards_pod_fqdns() {
        echo "redis-shard-98x-0.namespace.svc.cluster.local,redis-shard-98x-1.namespace.svc.cluster.local,redis-shard-7hy-0.namespace.svc.cluster.local,redis-shard-7hy-1.namespace.svc.cluster.local,redis-shard-jwl-0.namespace.svc.cluster.local,redis-shard-jwl-1.namespace.svc.cluster.local"
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0.namespace.svc.cluster.local,redis-shard-98x-1.namespace.svc.cluster.local,redis-shard-7hy-0.namespace.svc.cluster.local,redis-shard-7hy-1.namespace.svc.cluster.local,redis-shard-jwl-0.namespace.svc.cluster.local,redis-shard-jwl-1.namespace.svc.cluster.local"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes secondary nodes correctly when not using advertised ports"
        When call gen_initialize_redis_cluster_node "false"
        The status should be success
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"] should equal "redis-shard-98x-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-7hy-1"] should equal "redis-shard-7hy-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["redis-shard-jwl-1"] should equal "redis-shard-jwl-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-1"] should equal "redis-shard-98x-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-7hy-1"] should equal "redis-shard-7hy-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["redis-shard-jwl-1"] should equal "redis-shard-jwl-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes['redis-shard-98x-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['redis-shard-7hy-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['redis-shard-jwl-0'] should be blank
      End
    End

    Context "when failed to get ordinal of min lexicographical pod"
      extract_obj_ordinal() {
        return 1
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_POD_NAME_LIST
      }
      After "un_setup"

      It "returns error when failed to get ordinal of min lexicographical pod"
        When call gen_initialize_redis_cluster_node "true"
        The status should be failure
        The error should include "Failed to get the ordinal of the min lexicographical pod redis-shard-7hy-0 in gen_initialize_redis_cluster_node"
      End
    End

    Context "when failed to get host ip of pod"
      redis_config_get() {
        echo "127.0.0.1"
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@redis-shard-98x-redis-advertised-0:32024,redis-shard-98x-redis-advertised-1:31318.shard-7hy@redis-shard-7hy-redis-advertised-0:32025,redis-shard-7hy-redis-advertised-1:31319.shard-jwl@redis-shard-jwl-redis-advertised-0:32026,redis-shard-jwl-redis-advertised-1:31320"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_POD_NAME_LIST
        unset ALL_SHARDS_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when failed to get host ip of pod"
        When run gen_initialize_redis_cluster_node "true"
        The status should be failure
        The stderr should include "Failed to get host IP for pod: redis-shard-98x-0"
      End
    End

  Describe "gen_initialize_redis_cluster_primary_node()"
    It "calls gen_initialize_redis_cluster_node with 'true'"
      gen_initialize_redis_cluster_node() {
        [ "$1" = "true" ]
      }
      When call gen_initialize_redis_cluster_primary_node
      The status should be success
    End
  End

  Describe "gen_initialize_redis_cluster_secondary_nodes()"
    It "calls gen_initialize_redis_cluster_node with 'false'"
      gen_initialize_redis_cluster_node() {
        [ "$1" = "false" ]
      }
      When call gen_initialize_redis_cluster_secondary_nodes
      The status should be success
    End
  End

  Describe "initialize_redis_cluster()"
    check_initialize_nodes_empty() { return 0; }
    gen_initialize_redis_cluster_secondary_nodes() { return 0; }
    get_cluster_info_with_retry() { echo "cluster_known_nodes:3"; }
    count_node_slots() { echo 100; }
    check_node_in_cluster() { return 1; }

    Context "when failed to get primary nodes or primary nodes count is less than 3"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "exits with error when failed to get primary nodes or primary nodes count is less than 3"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to get primary nodes or the primary nodes count is less than 3"
      End
    End

    Context "when failed to create redis cluster when initializing"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 1
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "exits with error when failed to create redis cluster when initializing"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to create redis cluster when initializing"
      End
    End

    Context "when failed to check slots covered"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 0
      }

      check_slots_covered() {
        return 1
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to check slots covered"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to create redis cluster when checking slots covered"
        The stdout should include "Redis cluster initialized primary nodes successfully, cluster nodes: 10.42.0.1:6379 10.42.0.5:6379 10.42.0.3:6379"
      End
    End

    Context "when no secondary nodes to initialize"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 0
      }

      check_slots_covered() {
        return 0
      }

      gen_initialize_redis_cluster_secondary_nodes() {
        declare -gA initialize_redis_cluster_secondary_nodes
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns when no secondary nodes to initialize"
        When run initialize_redis_cluster
        The status should be success
        The output should include "No secondary nodes to initialize"
      End
    End

    Context "when failed to find the mapping primary node for secondary node"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 0
      }

      check_slots_covered() {
        return 0
      }

      gen_initialize_redis_cluster_secondary_nodes() {
        declare -gA initialize_redis_cluster_secondary_nodes
        initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      declare -gA initialize_pod_name_to_advertise_host_port_map
      initialize_pod_name_to_advertise_host_port_map=()

      It "exits with error when failed to find the mapping primary node for secondary node"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to find the mapping primary node for secondary node: redis-shard-98x-1"
        The stdout should include "Redis cluster initialized primary nodes successfully, cluster nodes: 10.42.0.1:6379 10.42.0.5:6379 10.42.0.3:6379"
        The stdout should include "Redis cluster check primary nodes slots covered successfully"
      End
    End

    Context "when failed to get the cluster id from cluster nodes of the mapping primary node"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 0
      }

      check_slots_covered() {
        return 0
      }

      gen_initialize_redis_cluster_secondary_nodes() {
        declare -gA initialize_redis_cluster_secondary_nodes
        initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
        initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-0"]="10.42.0.1:6379"
      }

      get_cluster_id() {
        echo ""
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to get the cluster id from cluster nodes of the mapping primary node"
        When run initialize_redis_cluster
        The status should be failure
        The stdout should include "Redis cluster check primary nodes slots covered successfully"
        The stderr should include "Failed to get the cluster id from cluster nodes of the mapping primary node: 10.42.0.1:6379"
      End
    End

    Context "when failed to initialize the secondary node"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["redis-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["redis-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 0
      }

      check_slots_covered() {
        return 0
      }

      gen_initialize_redis_cluster_secondary_nodes() {
        declare -gA initialize_redis_cluster_secondary_nodes
        initialize_redis_cluster_secondary_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
        initialize_pod_name_to_advertise_host_port_map["redis-shard-98x-0"]="10.42.0.1:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      secondary_replicated_to_primary() {
        return 1
      }

      setup() {
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to initialize the secondary node"
        When run initialize_redis_cluster
        The status should be failure
        The stdout should include "Redis cluster check primary nodes slots covered successfully"
        The stderr should include "Failed to initialize the secondary node redis-shard-98x-1, secondary replicated output:"
      End
    End
  End

  Describe "scale_out_redis_cluster_shard()"
    Context "when required environment variables are not set"
      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME=""
        export KB_CLUSTER_POD_FQDN_LIST=""
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "returns error when required environment variables are not set"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Error: Required environment variable CURRENT_SHARD_COMPONENT_SHORT_NAME, KB_CLUSTER_POD_FQDN_LIST are not set when scale out redis cluster shard"
      End
    End

    Context "when failed to initialize the default primary and secondary nodes for scale out"
      init_current_comp_default_nodes_for_scale_out() {
        return 1
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to initialize the default primary and secondary nodes for scale out"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Failed to initialize the default primary and secondary nodes for scale out"
        The stdout should include "skip the pod redis-shard-98x-1 as it belongs the component shard-98x"
      End
    End

    Context "when failed to generate primary nodes when scaling out"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node=()
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to generate primary nodes when scaling out"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Failed to generate primary nodes when scaling out"
        The stdout should include "Redis cluster scale out shard default primary and secondary nodes successfully"
      End
    End

    Context "when the current component shard is already scaled out"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      check_slots_covered() {
        return 0
      }

      check_current_shard_other_nodes_are_joined() {
        return 0
      }

      count_node_slots() {
        echo "16384"
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns success when the current component shard is already scaled out"
        When call scale_out_redis_cluster_shard
        The status should be success
        The output should include "The current component shard primary and replicas already joined the cluster."
        The output should include "Redis cluster scale out shard already owns 16384 slots and cluster is stable"
      End
    End

    Context "when no exist available node found or cluster status is not ok"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      check_slots_covered() {
        return 1
      }

      find_exist_available_node() {
        echo ""
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when no exist available node found or cluster status is not ok"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "No exist available node found or cluster status is not ok"
        The stdout should include "Redis cluster scale out shard default primary and secondary nodes successfully"
      End
    End

    Context "when failed to scale out shard primary node"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      check_slots_covered() {
        return 1
      }

      find_exist_available_node() {
        echo "10.42.0.2:6379"
      }

      scale_out_shard_primary_join_cluster() {
        return 1
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to scale out shard primary node"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Failed to scale out shard primary node redis-shard-98x-0"
        The stdout should include "Redis cluster scale out shard default primary and secondary nodes successfully"
      End
    End

    Context "when failed to scale out shard secondary node"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
        declare -gA scale_out_shard_default_other_nodes
        scale_out_shard_default_other_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      check_slots_covered() {
        return 1
      }

      find_exist_available_node() {
        echo "10.42.0.3:6379"
      }

      scale_out_shard_primary_join_cluster() {
        return 0
      }

      check_node_in_cluster() {
        if [ "$2" != "6379" ]; then
          echo "unexpected check_node_in_cluster port: $2" >&2
        fi
        return 1
      }

      secondary_replicated_to_primary() {
        return 1
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to scale out shard secondary node"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Failed to scale out shard secondary node redis-shard-98x-1"
        The error should not include "unexpected check_node_in_cluster port"
        The stdout should include "Redis cluster scale out shard primary node redis-shard-98x-0 successfully"
        The stdout should include "primary_node_with_port: 10.42.0.1:6379, primary_node_fqdn: 10.42.0.1, mapping_primary_cluster_id: cluster_id_123"
      End
    End

    Context "when failed to scale out shard reshard"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
        declare -gA scale_out_shard_default_other_nodes
        scale_out_shard_default_other_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
      }

      get_cluster_id() {
        echo "cluster_id_123"
      }

      check_slots_covered() {
        return 1
      }

      fix_unstable_cluster_and_defer() {
        return 0
      }

      count_node_slots() {
        echo "0"
      }

      find_exist_available_node() {
        echo "10.42.0.3:6379"
      }

      scale_out_shard_primary_join_cluster() {
        return 0
      }

      secondary_replicated_to_primary() {
        return 0
      }

      check_node_in_cluster() {
        if [ "$2" != "6379" ]; then
          echo "unexpected check_node_in_cluster port: $2" >&2
        fi
        return 1
      }

      scale_out_shard_reshard() {
        return 1
      }

      get_cluster_nodes_info() {
         cluster_nodes_info="4958e6dca033cd1b321922508553fab869a29d 10.42.0.227:6379@16379,redis-shard-98x-0.redis-shard-98x-headless.default.svc master - 0 1711958289570 4 connected 0-1364 5461-6826 10923-12287"$'\n'"7381c6dca033cd1b321922508553fab869a29e 10.42.0.228:6379@16379,redis-shard-7hy-1.redis-shard-7hy-headless.default.svc slave 4958e6dca033cd1b321922508553fab869a29d 0 1711958289570 4 connected"
         echo "$cluster_nodes_info"
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_NAME_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to scale out shard reshard"
        When call scale_out_redis_cluster_shard
        The status should be failure
        The error should include "Failed to scale out shard reshard"
        The error should not include "unexpected check_node_in_cluster port"
        The stdout should include "Redis cluster scale out shard secondary node redis-shard-98x-1 successfully"
      End
    End
  End

  Describe "scale_in_redis_cluster_shard()"

    Context "when required environment variables are not set"
      redis_config_get() {
        echo "127.0.0.1"
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME=""
        export KB_CLUSTER_POD_FQDN_LIST=""
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "returns 1 when required environment variables are not set"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "Error: Required environment variable CURRENT_SHARD_COMPONENT_SHORT_NAME, KB_CLUSTER_POD_FQDN_LIST are not set when scale in redis cluster shard"
      End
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
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1,redis-shard-kpl-0,redis-shard-kpl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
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
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0.redis-shard-98x-headless.kb-system.svc.cluster.local,redis-shard-98x-1.redis-shard-98x-headless.kb-system.svc.cluster.local,redis-shard-7hy-0.redis-shard-7hy-headless.kb-system.svc.cluster.local,redis-shard-7hy-1.redis-shard-7hy-headless.kb-system.svc.cluster.local,redis-shard-jwl-0.redis-shard-jwl-headless.kb-system.svc.cluster.local,redis-shard-jwl-1.redis-shard-jwl-headless.kb-system.svc.cluster.local,redis-shard-kpl-0.redis-shard-kpl-headless.kb-system.svc.cluster.local,redis-shard-kpl-1.redis-shard-kpl-headless.kb-system.svc.cluster.local"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "returns 1 when failed to rebalance the cluster for the current component when scaling in"
        When call scale_in_redis_cluster_shard
        The status should be failure
        The error should include "Failed to rebalance the cluster for the current component when scaling in"
        The stdout should include "other_component_nodes: redis-shard-7hy-0.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-7hy-1.redis-shard-7hy-headless.kb-system.svc.cluster.local:6379 redis-shard-jwl-0.redis-shard-jwl-headless.kb-system.svc.cluster.local:6379 redis-shard-jwl-1.redis-shard-jwl-headless.kb-system.svc.cluster.local:6379 redis-shard-kpl-0.redis-shard-kpl-headless.kb-system.svc.cluster.local:6379 redis-shard-kpl-1.redis-shard-kpl-headless.kb-system.svc.cluster.local:6379"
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
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1,redis-shard-kpl-0,redis-shard-kpl-1"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_COMPONENT_IS_SCALING_IN
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset KB_CLUSTER_POD_FQDN_LIST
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

  It "fails the replica map when the advertised port is missing"
    KB_CLUSTER_POD_NAME_LIST=redis-shard-a-0,redis-shard-a-1
    KB_CLUSTER_POD_FQDN_LIST=redis-shard-a-0.ns,redis-shard-a-1.ns
    ALL_SHARDS_ADVERTISED_PORT=shard-a@redis-shard-a-redis-advertised-0:31000
    redis_config_get() { printf 'cluster-announce-ip\n10.0.0.1\n'; }
    When call gen_initialize_redis_cluster_secondary_nodes
    The status should eq 1
    The stderr should include "Advertised port not found"
  End

  Describe "initialize_redis_cluster_on_first_shard()"
    declare -gA initialize_redis_cluster_primary_nodes
    check_cluster_initialized() { actions+="probe "; return "$cluster_rc"; }
    gen_initialize_redis_cluster_primary_node() {
      initialize_redis_cluster_primary_nodes=([a]=a:6379 [b]=b:6379 [c]=c:6379)
    }
    gen_initialize_redis_cluster_secondary_nodes() { return 0; }
    check_initialize_nodes_ready() { return 0; }
    redis-cli() {
      [[ "$*" == *DBSIZE* ]] || return 1
      echo "$dbsize"
      [[ "$dbsize" != error ]]
    }
    create_redis_cluster() { actions+="create "; }
    check_slots_covered() { return 0; }
    join_initial_secondary_nodes() { actions+="join "; return "$join_rc"; }
    get_cluster_info_with_retry() {
      [[ "$1" == redis-shard-1-0.ns && "$mock_known" != error ]] || return 1
      echo "cluster_known_nodes:$mock_known"
    }
    get_cluster_id() { echo "$id"; }
    count_node_slots() { echo "$mock_slots"; }

    # Case, self, cluster status, DBSIZE, known nodes, ID, slots, join status, expected status and calls.
    Parameters
      "non-first"    shard-z 1 0     1     id 0   0 0 ""
      "uncertain"    shard-1 2 0     1     id 0   0 1 "probe "
      "nonempty"     shard-1 1 1     1     id 0   0 1 "probe "
      "db-error"     shard-1 1 error 1     id 0   0 1 "probe "
      "fresh"        shard-1 1 0     1     id 0   0 0 "probe create join "
      "probe-error"  shard-1 0 0     error id 0   0 1 "probe "
      "bad-info"     shard-1 0 0     bad   id 0   0 1 "probe "
      "missing-id"   shard-1 0 0     4     "" 0   0 1 "probe "
      "bad-slots"    shard-1 0 0     4     id bad 0 1 "probe "
      "new-first"    shard-1 0 0     1     id 0   0 0 "probe "
      "zero-slots"   shard-1 0 0     4     id 0   0 0 "probe "
      "resume"       shard-1 0 9     4     id 1   0 0 "probe join "
      "join-error"   shard-1 0 0     4     id 1   1 1 "probe join "
      "missing-self" ""      0 0     4     id 1   0 1 ""
    End

    It "handles $1 without invoking scale-out"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-z:shard-z,shard-1:shard-1"
      CURRENT_SHARD_COMPONENT_SHORT_NAME="$2"
      CURRENT_SHARD_POD_NAME_LIST=redis-shard-1-1,redis-shard-1-0
      CURRENT_SHARD_POD_FQDN_LIST=redis-shard-1-1.ns,redis-shard-1-0.ns
      KB_CLUSTER_POD_FQDN_LIST="$CURRENT_SHARD_POD_FQDN_LIST,redis-shard-z-0.ns"
      SERVICE_PORT=6379
      cluster_rc="$3" dbsize="$4" mock_known="$5" id="$6" mock_slots="$7" join_rc="$8" actions=""
      scale_out_redis_cluster_shard() { actions+="scale "; }
      When call initialize_redis_cluster_on_first_shard
      The status should eq "$9"
      The variable actions should eq "${10}"
      The stdout should not include "scale out"
      The stderr should not include "replicate "
    End
  End

  Describe "join_initial_secondary_nodes()"
    declare -gA initialize_redis_cluster_primary_nodes initialize_redis_cluster_secondary_nodes
    declare -gA initialize_pod_name_to_advertise_host_port_map
    gen_initialize_redis_cluster_primary_node() {
      initialize_redis_cluster_primary_nodes[redis-a-0]=10.0.0.1:31000
      initialize_pod_name_to_advertise_host_port_map[redis-a-0]=10.0.0.1:31000
      [[ "$scenario" != map-error ]]
    }
    gen_initialize_redis_cluster_secondary_nodes() {
      initialize_redis_cluster_secondary_nodes[redis-a-1]=10.0.0.1:31001
    }
    get_cluster_info_with_retry() {
      [[ "$scenario" != unreachable ]] || return 1
      if [[ "$scenario" == new ]]; then echo cluster_known_nodes:1; else echo cluster_known_nodes:4; fi
    }
    get_cluster_id() { [[ "$scenario" == no-id ]] || echo primary; }
    count_node_slots() {
      if [[ "$scenario" == zero ]]; then echo 0; else echo 5000; fi
    }
    secondary_replicated_to_primary() {
      echo "replicate $1 $2 $3" >&2
      [[ "$1" == 10.0.0.1:31001 && "$2" == 10.0.0.1:31000 && "$3" == primary ]]
    }

    It "does not add a replica when the membership query fails"
      scenario=resume
      get_cluster_nodes_info() { return 1; }
      When call join_initial_secondary_nodes
      The status should eq 1
      The stderr should include "Failed to get cluster nodes info"
      The stderr should not include "replicate "
    End

    check_node_in_cluster() {
      lookups+="$3 "
      [[ "$scenario" == joined || "$lookups" == "$3 $3 " ]]
    }

    Context "when a replica must not be added"
      Parameters
        "map-error"   1 ""
        "unreachable" 1 ""
        "no-id"       1 ""
        "new"         0 ""
        "zero"        0 ""
        "joined"      0 "redis-a-1 "
      End

      It "handles $1 without adding a replica"
        scenario="$1" lookups=""
        When call join_initial_secondary_nodes
        The status should eq "$2"
        The variable lookups should eq "$3"
        The stderr should not include "replicate "
        The stdout should not include "initialized secondary"
      End
    End

    It "rebuilds stale maps and uses the same identity for membership and verification"
      scenario=resume lookups=""
      initialize_redis_cluster_secondary_nodes[stale-1]=invalid
      When call join_initial_secondary_nodes
      The status should eq 0
      The stderr should include "replicate 10.0.0.1:31001 10.0.0.1:31000 primary"
      The variable lookups should eq "redis-a-1 redis-a-1 "
      The stdout should include "successfully"
    End
  End

  Describe "verify_secondary_in_all_primaries()"
    get_cluster_info_with_retry() {
      case "$1" in
        empty) echo cluster_known_nodes:1 ;;
        bad) echo cluster_known_nodes:invalid ;;
        offline) return 1 ;;
        *) echo cluster_known_nodes:4 ;;
      esac
    }
    get_cluster_id() { [[ "$1" == missing ]] || echo id; }
    count_node_slots() {
      case "$1" in
        zero) echo 0 ;;
        error) echo 0; return 1 ;;
        malformed) echo invalid ;;
        *) echo 5 ;;
      esac
    }
    check_node_in_cluster() { checked+="$1 "; }

    Parameters
      "empty" 0
      "zero" 0
      "bad" 1
      "offline" 1
      "missing" 1
      "error" 1
      "malformed" 1
    End

    It "filters $1 only on confirmed state and stops on probe errors"
      checked=""
      When call verify_secondary_in_all_primaries replica active:6379 "$1:6379"
      The status should eq "$2"
      The variable checked should eq "active "
      The stderr should not include "after retry"
    End
  End

  Describe "replica identity in CLUSTER NODES"
    get_cluster_nodes_info() {
      printf '%s\n' "p 10.0.0.1:31000@41000,redis-a-0.ns myself,master - 0 0 1 connected 0-5000" \
        "r 10.0.0.1:31001@41001,redis-a-10.ns slave p 0 0 1 connected"
    }
    Parameters
      "redis-a-10" 0
      "redis-a-1" 1
      "10.0.0.1:31001" 0
      "10.0.0.1:3100" 1
    End
    It "checks the whole Pod name or advertised address for $1"
      When call check_node_in_cluster 10.0.0.1 31000 "$1" strict
      The status should eq "$2"
    End
  End

  Describe "add_redis_cluster_shard()"
    copy_redis_cluster_acl() { calls+=acl; return "$acl_status"; }
    scale_out_redis_cluster_shard() { calls+=scale; return "$scale_status"; }

    Parameters
      "short-name" shard-new 0 0 1 ""
      "acl-error" redis-shard-new 1 0 1 acl
      "matched" redis-shard-new 0 0 0 aclscale
      "unset" unset 0 0 0 aclscale
      "scale-error" redis-shard-new 0 1 1 aclscale
    End

    It "handles $1 and preserves ACL-before-join ordering"
      CURRENT_SHARD_COMPONENT_NAME=redis-shard-new
      SERVICE_VERSION=7.2.7
      KB_ADD_SHARD_NAME="$2"
      [[ "$2" != unset ]] || unset KB_ADD_SHARD_NAME
      calls="" acl_status="$3" scale_status="$4"
      When call add_redis_cluster_shard
      The status should eq "$5"
      The variable calls should eq "$6"
      The stderr should not include "command not found"
    End
  End

  Describe "scale_out_redis_cluster_shard() retries without fixing slots"
    init_current_comp_default_nodes_for_scale_out() {
      declare -gA scale_out_shard_default_primary_node
      scale_out_shard_default_primary_node[redis-new-0]=new:6379
    }
    get_cluster_id() {
      [[ "$scenario" == no-id ]] || echo node
      [[ "$scenario" != id-error ]]
    }
    check_slots_covered() {
      checks=$((checks + 1))
      [[ "$scenario" != no-anchor && ( "$scenario" != unstable || "$checks" == 1 ) ]]
    }
    find_exist_available_node() { return 0; }
    check_current_shard_other_nodes_are_joined() { return 0; }
    count_node_slots() { echo 4096; }
    fix_unstable_cluster_and_defer() { writes+=fix; }
    fix_cluster_slots() { writes+=fix; }
    scale_out_shard_reshard() { writes+=reshard; }
    scale_out_shard_primary_join_cluster() { writes+="join"; }

    Parameters
      "no-anchor" 1
      "unstable" 1
      "no-id" 1
      "id-error" 1
      "complete" 0
    End

    It "handles $1 with no fix, duplicate join or unnecessary reshard"
      CURRENT_SHARD_COMPONENT_NAME=redis-new
      CURRENT_SHARD_COMPONENT_SHORT_NAME=new
      CURRENT_SHARD_POD_NAME_LIST=redis-new-0
      KB_CLUSTER_POD_NAME_LIST=redis-a-0,redis-b-0,redis-c-0,redis-new-0
      KB_CLUSTER_POD_FQDN_LIST="$KB_CLUSTER_POD_NAME_LIST"
      KB_CLUSTER_COMPONENT_LIST=a,b,c,new
      SERVICE_PORT=6379
      checks=0 writes="" scenario="$1"
      When call scale_out_redis_cluster_shard
      The status should eq "$2"
      The variable writes should eq ""
      The stdout should include "scale out shard default primary"
      The stderr should not include "cluster fix"
    End
  End
End
