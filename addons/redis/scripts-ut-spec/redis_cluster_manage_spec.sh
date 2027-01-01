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

    Context "invalid initialization addresses"
      Parameters
        "redis-shard-98x-0" "shard-98x@advertised-1:30000"
        "redis-shard-98x-0" "shard-98x@advertised-0:bad"
        "redis-shard-98x-0" "shard-98x@advertised-0:"
        "redis-shard-98x-bad" ""
      End

      It "rejects an invalid ordinal or missing numeric port for $1 ($2)"
        KB_CLUSTER_POD_NAME_LIST=redis-shard-98x-0
        KB_CLUSTER_POD_FQDN_LIST=$1
        ALL_SHARDS_ADVERTISED_PORT=$2
        When call gen_initialize_redis_cluster_node true
        The status should eq 1
        The stderr should include "$1"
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

  Describe "secondary membership during initialization and scale-out"
    setup_secondary() {
      SERVICE_PORT=6379
      CURRENT_SHARD_COMPONENT_NAME=shard-a
      CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-a
      CURRENT_SHARD_POD_NAME_LIST=shard-a-0,shard-a-1
      KB_CLUSTER_POD_NAME_LIST=$CURRENT_SHARD_POD_NAME_LIST
      KB_CLUSTER_POD_FQDN_LIST=shard-a-0.example,shard-a-1.example
      network_mode=$1
      if [ "$network_mode" = default ]; then
        endpoint=shard-a-1.example:6379
        neighbor=10.0.0.4:6379@16379,shard-a-10.example
        exact=10.0.0.3:6379@16379,shard-a-1.example
      else
        endpoint=10.0.0.3:7001
        neighbor=10.0.0.3:7002@17002
        exact=10.0.0.3:7001@17001
      fi
      declare -gA scale_out_shard_default_primary_node=([shard-a-0]=a:6379)
      declare -gA scale_out_shard_default_other_nodes=([shard-a-1]="$endpoint")
    }

    gen_initialize_redis_cluster_primary_node() {
      initialize_redis_cluster_primary_nodes=([shard-a-0]=a:6379 [b]=b:6379 [c]=c:6379)
      initialize_pod_name_to_advertise_host_port_map[shard-a-0]=a:6379
    }
    gen_initialize_redis_cluster_secondary_nodes() { initialize_redis_cluster_secondary_nodes[shard-a-1]=$endpoint; }
    check_initialize_nodes_empty() { :; }
    get_cluster_info_with_retry() { echo cluster_known_nodes:3; }
    check_initialize_nodes_ready() { :; }
    create_redis_cluster() { :; }
    check_slots_covered() { :; }
    init_other_components_and_pods_info() { :; }
    init_current_comp_default_nodes_for_scale_out() { :; }
    check_current_shard_other_nodes_are_joined() { return 1; }
    count_node_slots() { echo 16384; }
    secondary_replicated_to_primary() {
      [[ "$joined" == false ]] || return 1
      echo "replicate $1"
    }
    get_cluster_nodes_info() {
      echo "p 10.0.0.1:6379@16379 myself,master - 0 1 1 connected"
      echo "s $neighbor slave p 0 1 1 connected"
      if [[ "$joined" == true || ( "$joined" == partial && "$1" == a ) ]]; then
        echo "r $exact slave p 0 1 1 connected"
      fi
    }

    Parameters
      default
      host_network
    End

    It "verifies the exact $1 secondary on all primaries"
      setup_secondary "$1"
      joined=true
      When call initialize_redis_cluster
      The status should be success
      The output should include "verified in all primaries"
      The output should not include "initialized secondary node"
    End

    It "waits for a $1 replica already attached but missing on another primary"
      setup_secondary "$1"
      joined=partial
      When call join_initial_secondary_nodes
      The status should eq 1
      The stderr should include "Failed to verify secondary node"
      The stdout should not include "initialized secondary node"
    End

    It "rejects a different $1 secondary during initialization"
      setup_secondary "$1"
      joined=false
      When call initialize_redis_cluster
      The status should be failure
      The stderr should include "Failed to verify secondary node"
      The stdout should include "initialized secondary node"
    End

    It "skips replication of the exact $1 secondary"
      setup_secondary "$1"
      joined=true
      When call scale_out_redis_cluster_shard
      The status should be success
      The stdout should include "already joined the cluster, skip replicating"
    End

    It "replicates a missing $1 secondary despite a similar address"
      setup_secondary "$1"
      joined=false
      When call scale_out_redis_cluster_shard
      The status should be success
      The stdout should include "replicate $endpoint"
    End
  End

  Describe "initialize_redis_cluster()"
    check_initialize_nodes_empty() { :; }
    gen_initialize_redis_cluster_secondary_nodes() { :; }
    get_cluster_info_with_retry() { echo cluster_known_nodes:3; }
    count_node_slots() { echo 5461; }
    get_cluster_nodes_info() {
      echo "cluster_id_123 10.42.0.1:6379@16379 myself,master - 0 1 1 connected 0-5460"
      echo "other 10.42.0.3:6379@16379 master - 0 1 1 connected 5461-10921"
    }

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
        The stderr should include "Failed to get the cluster id from cluster nodes of the mapping primary node: 10.42.0.1:6379"
        The stdout should include "Redis cluster check primary nodes slots covered successfully"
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
        The stderr should include "Failed to initialize the secondary node redis-shard-98x-1, secondary replicated output:"
        The stdout should include "mapping_primary_fqdn: 10.42.0.1, mapping_primary_endpoint_with_port: 10.42.0.1:6379, mapping_primary_cluster_id: cluster_id_123"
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
        echo "unexpected cluster fix" >&2
        return 1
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

  Describe "initialize_or_scale_out_redis_cluster()"
    ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-98x:a,shard-7hy:b,shard-jwl:c"

    Context "when Redis Cluster is not initialized"
      check_cluster_initialized() {
        return 1
      }

      initialize_redis_cluster() {
        return 0
      }

      setup() {
        CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-7hy
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "initializes Redis Cluster successfully"
        When run initialize_or_scale_out_redis_cluster
        The status should be success
        The output should include "Redis Cluster not initialized, initializing..."
        The output should include "Redis Cluster initialized successfully"
      End
    End

    Context "when Redis Cluster is already initialized"
      check_cluster_initialized() {
        return 0
      }

      scale_out_redis_cluster_shard() {
        return 0
      }

      sync_acl_for_redis_cluster_shard() {
        return 0
      }

      setup() {
        CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-98x
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "scales out Redis Cluster shard successfully"
        When run initialize_or_scale_out_redis_cluster
        The status should be success
        The output should include "Redis Cluster already initialized, scaling out the shard..."
        The output should include "Redis Cluster scale out shard successfully"
      End
    End

    Context "when failed to initialize Redis Cluster"
      check_cluster_initialized() {
        return 1
      }

      initialize_redis_cluster() {
        return 1
      }

      setup() {
        CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-7hy
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "exits with status 1 when failed to initialize Redis Cluster"
        When run initialize_or_scale_out_redis_cluster
        The status should be failure
        The stderr should include "Failed to initialize Redis Cluster"
        The stdout should include "Redis Cluster not initialized, initializing.."
      End
    End

    Context "when failed to scale out Redis Cluster shard"
      check_cluster_initialized() {
        return 0
      }

      # Isolate the scale-out failure path from the redis-cli-dependent ACL
      # prerequisite (mirrors the sibling Context above). sync_acl now fails
      # closed without redis-cli, so it must be mocked to reach scale-out.
      sync_acl_for_redis_cluster_shard() {
        return 0
      }

      scale_out_redis_cluster_shard() {
        return 1
      }

      setup() {
        CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-98x
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1,redis-shard-7hy-0,redis-shard-7hy-1,redis-shard-jwl-0,redis-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_FQDN_LIST
      }
      After "un_setup"

      It "exits with status 1 when failed to scale out Redis Cluster shard"
        When run initialize_or_scale_out_redis_cluster
        The status should be failure
        The stderr should include "Failed to scale out Redis Cluster shard"
        The stdout should include "Redis Cluster already initialized, scaling out the shard..."
      End
    End
  End

  Describe "fresh cluster preflight"
    get_configured_announce_ip() { echo "$1"; }
    check_initialize_nodes_ready() { checks+="ready$# "; }
    redis_cluster_cli() {
      [[ $* == *DBSIZE ]] || return 1
      if [[ $2 == b-0 ]]; then echo 1; else echo 0; fi
    }
    create_redis_cluster() { checks+=create; return 1; }

    It "checks readiness and blocks creation on a nonempty primary"
      KB_CLUSTER_POD_NAME_LIST=a-0,b-0,c-0,a-1
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      declare -gA initialize_redis_cluster_primary_nodes initialize_redis_cluster_secondary_nodes initialize_pod_name_to_advertise_host_port_map
      initialize_redis_cluster_primary_nodes[stale]=stale:6379
      initialize_redis_cluster_secondary_nodes[stale]=stale:6379
      initialize_pod_name_to_advertise_host_port_map[stale]=stale:6379
      checks=""
      When call initialize_redis_cluster
      The status should eq 1
      The variable checks should equal "ready3 ready1 "
      The variable initialize_pod_name_to_advertise_host_port_map[stale] should be blank
      The stderr should include "b-0:6379"
    End
  End

  Describe "initial replica propagation"
    get_joined_primary_id() {
      case "$1" in
        new) return 0 ;;
        down) return 1 ;;
        *) echo owner ;;
      esac
    }
    check_initial_secondary_replication() { checked+="$1:$2/$3/$4 "; }

    It "leaves replicas of a concurrent zero-slot shard untouched"
      KB_CLUSTER_POD_NAME_LIST=a-0,b-0,c-0,new-0,new-1
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      get_joined_primary_id() { [[ $1 == new-0 ]] || return 1; }
      checked=""
      When call join_initial_secondary_nodes
      The status should eq 0
      The variable checked should be blank
      The stdout should not include "verified in all primaries"
    End

    It "only checks the primaries that own slots"
      checked=""
      When call verify_secondary_in_all_primaries replica owner a:6379 new:6379 c:6380
      The status should be success
      The variable checked should equal "a:6379/replica/owner c:6380/replica/owner "
    End

    It "does not treat a failed primary probe as a confirmed standalone node"
      checked=""
      When call verify_secondary_in_all_primaries replica owner down:6379
      The status should eq 1
      The variable checked should be blank
    End
  End

  Describe "initial replica address before init_environment"
    get_joined_primary_id() { echo owner; }
    get_configured_announce_ip() { echo 10.0.0.1; }
    get_cluster_nodes_info() {
      echo "owner 10.0.0.1:7000@17000 myself,master - 0 1 1 connected 0-5460"
      echo "replica 10.0.0.1:7001@17001 slave owner 0 1 1 connected"
    }

    It "keeps the advertised port on a shared host"
      KB_CLUSTER_POD_NAME_LIST=a-0,b-0,c-0,a-1
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      ALL_SHARDS_ADVERTISED_PORT="a@a-svc-0:7000,a-svc-1:7001.b@b-svc-0:7003.c@c-svc-0:7004"
      When call join_initial_secondary_nodes
      The status should be success
      The output should include "verified in all primaries"
    End
  End

  Describe "interrupted initial replica join"
    setup_join() {
      calls=$(mktemp)
      network_mode=default
      initialize_redis_cluster_primary_nodes=([a-0]=a:6379 [b-0]=b:6379 [c-0]=c:6379)
      initialize_redis_cluster_secondary_nodes=([a-1]=a-1.example:6379)
      initialize_pod_name_to_advertise_host_port_map[a-0]=a:6379
    }
    Before "setup_join"
    cleanup_join() { rm -f "$calls"; }
    After "cleanup_join"

    prepare_initialize_nodes() { :; }
    get_joined_primary_id() { echo "$1-id"; }
    secondary_replicated_to_primary() { echo add-node >> "$calls"; return 1; }
    sleep_when_ut_mode_false() { :; }

    get_cluster_nodes_info() {
      local role="master -" id=replica slots=""
      [[ $scenario != unavailable ]] || return 1
      if [[ $scenario == denied ]]; then echo 'NOPERM cluster nodes'; return 0; fi
      echo "a-id 10.0.0.1:6379@16379 master - 0 1 1 connected 0-5460"
      if [[ "$1:$2" == a-1.example:6379 ]]; then
        role="myself,master -"
        case "$scenario" in
          moved) id=new ;;
          open) slots=" [12-<-b-id]" ;;
          other) role="myself,slave b-id" ;;
          attached) role="myself,slave a-id"; echo "attached" >> "$calls" ;;
          down) return 1 ;;
        esac
      elif [[ $scenario == lag && $1 != b ]] || grep -Eq 'REPLICATE|attached' "$calls"; then
        role="slave a-id"
      else
        case "$scenario" in
          slots) slots=" 5461" ;;
          failed-node) role="slave,fail a-id" ;;
          pending-failure) role="master,fail? -" ;;
          handshake|noaddr) role="master,$scenario -" ;;
          wrong) role="slave b-id" ;;
          ambiguous) echo "stale 10.0.0.3:6379@16379,a-1.example master - 0 1 1 connected" ;;
        esac
      fi
      printf '%s 10.0.0.2:6379@16379,a-1.example %s 0 1 1 connected%s\r\n' "$id" "$role" "$slots"
    }

    redis-cli() {
      [[ $REDISCLI_AUTH == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
      case "$*" in
        "--tls -h a-1.example -p 6379 DBSIZE")
          printf 'DBSIZE' >> "$calls"
          if [[ $scenario == data ]]; then echo 1; else echo 0; fi ;;
        "--tls -h a-1.example -p 6379 CLUSTER REPLICATE a-id")
          printf ' REPLICATE' >> "$calls"
          if [[ $scenario == rejected ]]; then echo ERR; return 0; fi
          printf 'OK\r\n'
          [[ $scenario != failed ]] ;;
        *) return 1 ;;
      esac
    }

    retry_join() {
      local scenario=$1 ut_mode=false REDIS_DEFAULT_PASSWORD='replica-secret' REDIS_CLI_TLS_CMD=--tls rc=0
      set -x
      join_initial_secondary_nodes || rc=$?
      [[ $- == *x* ]] || return 9
      set +x
      return "$rc"
    }

    Parameters
      empty 0 "DBSIZE REPLICATE"
      data 1 "DBSIZE"
      failed 1 "DBSIZE REPLICATE"
      rejected 1 "DBSIZE REPLICATE"
      attached 0 "attached"
      slots 1 ""
      open 1 ""
      wrong 1 ""
      other 1 ""
      moved 1 ""
      failed-node 1 ""
      pending-failure 1 ""
      handshake 1 ""
      noaddr 1 ""
      ambiguous 1 ""
      down 1 ""
      unavailable 1 ""
      denied 1 ""
      lag 1 ""
    End

    It "completes an interrupted add-node only after verifying replication ($1)"
      When run retry_join "$1"
      The status should eq "$2"
      The stdout should not include "replica-secret"
      The stderr should not include "replica-secret"
      The contents of file "$calls" should equal "$3"
    End
  End

  Describe "postProvision routing"
    check_cluster_initialized() { return "$probe"; }
    initialize_redis_cluster() { actions+=create; }
    sync_acl_for_redis_cluster_shard() { actions+=acl; [[ "$scenario" != acl-failure ]]; }
    scale_out_redis_cluster_shard() { actions+=" scale"; }
    join_initial_secondary_nodes() { actions+="join"; [[ "$scenario" != join-failure ]]; }
    check_slots_covered() { actions+=" check $*"; [[ "$scenario" != unstable ]]; }
    get_cluster_info_with_retry() {
      [[ "$1:$2" == a-0.example:7100 ]] || return 1
      case "$scenario" in
        down) return 1 ;;
        fresh) echo cluster_known_nodes:1 ;;
        *) echo cluster_known_nodes:4 ;;
      esac
    }
    get_cluster_id() { echo owner; }
    count_node_slots() {
      case "$scenario" in
        zero) echo 0 ;;
        partial) echo 4095 ;;
        invalid) echo invalid ;;
        *) echo 4096 ;;
      esac
    }

    Parameters
      a 1 fresh 0 create
      b 1 fresh 0 ""
      a 2 down 1 ""
      b 2 down 1 ""
      b 0 healthy 0 "acl scale"
      b 0 acl-failure 1 acl
      a 0 fresh 0 "acl scale"
      a 0 zero 0 "acl scale"
      a 0 partial 0 "acl scale"
      a 0 healthy 0 "join check a-0.example:7100 7100"
      a 0 join-failure 1 join
      a 0 unstable 1 "join check a-0.example:7100 7100"
      a 0 down 1 ""
      a 0 invalid 1 ""
      a 0 bad-port 1 ""
    End

    It "routes shard $1 with probe $2 and $3"
      CURRENT_SHARD_COMPONENT_SHORT_NAME=$1
      ALL_SHARDS_COMPONENT_SHORT_NAMES="d:d,b:b,a:a,c:c"
      CURRENT_SHARD_POD_FQDN_LIST="a-1.example,a-0.example"
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a:7100"
      probe=$2 scenario=$3 actions=""
      if [[ "$scenario" == bad-port ]]; then
        REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a:invalid"
        get_cluster_info_with_retry() { echo cluster_known_nodes:1; }
      fi
      When call initialize_or_scale_out_redis_cluster
      The status should eq "$4"
      The variable actions should equal "$5"
      The stdout should not include "Sleeping"
      The stderr should not include "syntax error"
    End
  End

  Describe "scale-out without automatic cluster repair"
    init_other_components_and_pods_info() { other_component_nodes=(new:6379 old:6379); }
    init_current_comp_default_nodes_for_scale_out() { scale_out_shard_default_primary_node[x]=x:6379; }
    get_cluster_id() { echo primary; [[ $scenario != id-failure ]]; }
    check_slots_covered() {
      [[ $scenario == unstable && $checked != yes ]] || return 1
      checked=yes
    }
    check_current_shard_other_nodes_are_joined() { :; }
    count_node_slots() { echo 4096; }
    find_exist_available_node() { echo old:6379; return 1; }
    fix_unstable_cluster_and_defer() { echo "unexpected fix" >&2; }
    scale_out_shard_primary_join_cluster() { echo "unexpected join" >&2; }
    scale_out_shard_reshard() { echo "unexpected reshard" >&2; }
    forget_fail_node_when_cluster_is_ok() { echo "unexpected forget" >&2; }

    Parameters
      unstable "not stable"
      id-failure "cluster id"
      anchor-failure "No exist available node"
    End

    It "stops before repair, join or reshard on $1"
      scenario=$1
      CURRENT_SHARD_COMPONENT_SHORT_NAME=x CURRENT_SHARD_COMPONENT_NAME=x
      CURRENT_SHARD_POD_NAME_LIST=x-0 KB_CLUSTER_POD_NAME_LIST=x-0,b-0,c-0,d-0
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      When call scale_out_redis_cluster_shard
      The status should eq 1
      The stderr should include "$2"
      The stderr should not include "unexpected"
      The stdout should include "default primary"
    End
  End

  It "avoids POSIX character classes in the ACL parser for mawk 1.3.3"
    When call declare -f sync_acl_for_redis_cluster_shard
    The output should not include "[:"
  End

  Describe "ACL synchronization under xtrace"
    get_cluster_info_with_retry() {
      case "$1:$2" in
        src-0:7100) printf 'cluster_state:ok:extra\r\n' ;;
        src-1:7100) printf 'other_cluster_state:ok\r\ncluster_state:ok \r\n' ;;
      esac
    }
    redis-cli() {
      case "$*" in
        *"src-1"*"ACL LIST") printf 'user default on\r\n\r\nuser app on >rule-secret ~* +get\r\n' ;;
        *"dst-0 -p 7200 ACL SETUSER app on >rule-secret ~* +get") printf 'OK\r\n' ;;
        *"dst-0 -p 7200 ACL SAVE") printf '%s\r\n' "$save_reply" ;;
        *) echo "unexpected ACL command" >&2; return 1 ;;
      esac
    }
    traced_acl() {
      local ut_mode=false REDIS_DEFAULT_PASSWORD='acl-secret' rc=0
      local KB_CLUSTER_POD_FQDN_LIST=dst-0,src-0,src-1 CURRENT_SHARD_POD_FQDN_LIST=dst-0
      local REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=src:7100,dst:7200
      set -x
      sync_acl_for_redis_cluster_shard || rc=$?
      [[ $- == *x* ]] || return 9
      set +x
      echo "ACL returned $rc"
      return "$rc"
    }
    Parameters
      OK 0
      ERR 1
    End
    It "validates CRLF rules and restores tracing after SAVE replies $1"
      save_reply=$1
      When run traced_acl
      The status should eq "$2"
      The stdout should include "ACL returned $2"
      The stdout should not include "secret"
      The stderr should not include "secret"
      The stderr should not include "unexpected ACL command"
    End
  End

  Describe "sync_acl_for_redis_cluster_shard()"
    # Contract: only a pod that reports cluster_state "ok" AND returns a
    # successful ACL LIST may be trusted as the sync source; otherwise the
    # action must fail closed rather than silently skip ACL synchronization.
    get_pod_service_port_by_network_mode() {
      echo "6379"
    }

    setup_sync_acl() {
      export KB_CLUSTER_POD_FQDN_LIST="src-0,src-1"
      export CURRENT_SHARD_POD_FQDN_LIST="dst-0"
      export SERVICE_PORT="6379"
      export REDIS_DEFAULT_PASSWORD=""
    }
    Before "setup_sync_acl"

    un_setup_sync_acl() {
      unset KB_CLUSTER_POD_FQDN_LIST CURRENT_SHARD_POD_FQDN_LIST SERVICE_PORT REDIS_DEFAULT_PASSWORD
    }
    After "un_setup_sync_acl"

    Context "when reachable pods never report cluster_state ok"
      get_cluster_info_with_retry() {
        # reachable (rc 0) but empty/undetermined state
        echo ""
        return 0
      }

      It "fails closed instead of silently skipping ACL sync"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stderr should include "Failed to get ACL LIST from other shard pods"
        The stdout should include "Sync ACL rules for redis cluster shard..."
      End
    End

    Context "when the source pod is ok but ACL LIST fails"
      get_cluster_info_with_retry() {
        printf 'cluster_state:ok\n'
        return 0
      }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) return 1 ;;
          *) echo "OK" ;;
        esac
      }

      It "does not treat a failed ACL LIST as 'no rules'; fails closed"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules for redis cluster shard..."
        The stderr should include "Failed to get ACL LIST from other shard pods"
      End
    End

    Context "when only the target shard can answer"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'user default on nopass ~* +@all\n'; }
      test_only_target() {
        KB_CLUSTER_POD_FQDN_LIST="dst-0"
        sync_acl_for_redis_cluster_shard
      }
      It "does not select itself as an ACL source"
        When run test_only_target
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when no target pod is available"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'user default on nopass ~* +@all\n'; }
      test_no_target() {
        CURRENT_SHARD_POD_FQDN_LIST=""
        sync_acl_for_redis_cluster_shard
      }
      It "does not report success without targets"
        When run test_no_target
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Missing ACL target"
      End
    End

    Context "when the CLI reports a Redis error but exits zero"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'NOPERM this user has no permissions to run the command\n'; }

      It "does not treat the error as an empty user list"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when the list is empty despite a successful exit"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { return 0; }

      It "requires the default user before accepting a source"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when a target rejects the ACL write"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser app on nopass ~* +get\n' ;;
          *"ACL SETUSER"*) echo "ERR rejected" ;;
          *) echo "OK" ;;
        esac
      }
      It "does not proceed after a failed SETUSER"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to apply ACL"
      End
    End

    Context "when a target cannot persist updated ACLs"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser app on nopass ~* +get\n' ;;
          *"ACL SAVE"*) return 1 ;;
          *) echo "OK" ;;
        esac
      }
      It "requires a successful ACL SAVE"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to save ACL"
      End
    End

    Context "when a source pod returns ACL rules (happy path)"
      get_cluster_info_with_retry() {
        printf 'cluster_state:ok\n'
        return 0
      }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser appuser on >secret ~* +@all\n' ;;
          *) echo "OK" ;;
        esac
      }

      It "syncs non-default ACL users without failing"
        When run sync_acl_for_redis_cluster_shard
        The status should be success
        The stdout should include "Sync ACL rules for redis cluster shard..."
        The stderr should not include "Failed to get ACL LIST from other shard pods"
      End
    End
  End
End
