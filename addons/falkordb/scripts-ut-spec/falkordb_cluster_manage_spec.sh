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

Describe "FalkorDB Cluster Manage Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../falkordb-cluster-scripts/falkordb-cluster-common.sh
  Include ../falkordb-cluster-scripts/falkordb-cluster-manage.sh

  init() {
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  redis_config_get() {
    echo "cluster-announce-ip"
    case "$1" in
      *sxj-0*) echo "10.42.0.1" ;;
      *sxj-1*) echo "10.42.0.2" ;;
      *98x-0*) echo "10.42.0.1" ;;
      *98x-1*) echo "10.42.0.2" ;;
      *7hy-0*) echo "10.42.0.3" ;;
      *7hy-1*) echo "10.42.0.4" ;;
      *jwl-0*) echo "10.42.0.5" ;;
      *jwl-1*) echo "10.42.0.6" ;;
      *) echo "$1" ;;
    esac
  }

  cleanup() {
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "init_environment()"
    Context "when KB main provides declared shard variables"
      init_environment_and_print_vars() {
        init_environment
        echo "ALL_SHARDS_POD_NAME_LIST_COMBINED=$ALL_SHARDS_POD_NAME_LIST_COMBINED"
        echo "ALL_SHARDS_POD_FQDN_LIST_COMBINED=$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
        echo "CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE=$CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE"
        echo "CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=$CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE"
        echo "ALL_SHARDS_COMPONENT_LIST=$ALL_SHARDS_COMPONENT_LIST"
        echo "ALL_SHARDS_UNDELETED_COMPONENT_LIST=$ALL_SHARDS_UNDELETED_COMPONENT_LIST"
      }

      setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset ALL_SHARDS_COMPONENT_LIST
        unset ALL_SHARDS_DELETING_COMPONENT_LIST
        unset ALL_SHARDS_UNDELETED_COMPONENT_LIST
        export ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-fgt:shard-fgt,shard-2qk:shard-2qk,shard-r7s:shard-r7s"
        export ALL_SHARDS_POD_NAME_LIST=""
        export ALL_SHARDS_POD_NAME_LIST_SHARD_FGT="fdb-cl-debug-shard-fgt-0,fdb-cl-debug-shard-fgt-1"
        export ALL_SHARDS_POD_NAME_LIST_SHARD_2QK="fdb-cl-debug-shard-2qk-0,fdb-cl-debug-shard-2qk-1"
        export ALL_SHARDS_POD_NAME_LIST_SHARD_R7S="fdb-cl-debug-shard-r7s-0,fdb-cl-debug-shard-r7s-1"
        export ALL_SHARDS_POD_FQDN_LIST=""
        export ALL_SHARDS_POD_FQDN_LIST_SHARD_FGT="fdb-cl-debug-shard-fgt-0.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local,fdb-cl-debug-shard-fgt-1.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local"
        export ALL_SHARDS_POD_FQDN_LIST_SHARD_2QK="fdb-cl-debug-shard-2qk-0.fdb-cl-debug-shard-2qk-headless.default.svc.cluster.local,fdb-cl-debug-shard-2qk-1.fdb-cl-debug-shard-2qk-headless.default.svc.cluster.local"
        export ALL_SHARDS_POD_FQDN_LIST_SHARD_R7S="fdb-cl-debug-shard-r7s-0.fdb-cl-debug-shard-r7s-headless.default.svc.cluster.local,fdb-cl-debug-shard-r7s-1.fdb-cl-debug-shard-r7s-headless.default.svc.cluster.local"
        export CURRENT_SHARD_POD_NAME_LIST="fdb-cl-debug-shard-fgt-0,fdb-cl-debug-shard-fgt-1"
        export CURRENT_SHARD_POD_FQDN_LIST="fdb-cl-debug-shard-fgt-0.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local,fdb-cl-debug-shard-fgt-1.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_COMPONENT_SHORT_NAMES
        unset ALL_SHARDS_POD_NAME_LIST
        unset ALL_SHARDS_POD_NAME_LIST_SHARD_FGT
        unset ALL_SHARDS_POD_NAME_LIST_SHARD_2QK
        unset ALL_SHARDS_POD_NAME_LIST_SHARD_R7S
        unset ALL_SHARDS_POD_FQDN_LIST
        unset ALL_SHARDS_POD_FQDN_LIST_SHARD_FGT
        unset ALL_SHARDS_POD_FQDN_LIST_SHARD_2QK
        unset ALL_SHARDS_POD_FQDN_LIST_SHARD_R7S
        unset CURRENT_SHARD_POD_NAME_LIST
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset ALL_SHARDS_COMPONENT_LIST
        unset ALL_SHARDS_DELETING_COMPONENT_LIST
        unset ALL_SHARDS_UNDELETED_COMPONENT_LIST
      }
      After "un_setup"

      It "initializes addon-owned topology variables from declared shard variables"
        When call init_environment_and_print_vars
        The status should be success
        The output should include "ALL_SHARDS_POD_NAME_LIST_COMBINED=fdb-cl-debug-shard-2qk-0,fdb-cl-debug-shard-2qk-1,fdb-cl-debug-shard-fgt-0,fdb-cl-debug-shard-fgt-1,fdb-cl-debug-shard-r7s-0,fdb-cl-debug-shard-r7s-1"
        The output should include "ALL_SHARDS_POD_FQDN_LIST_COMBINED=fdb-cl-debug-shard-2qk-0.fdb-cl-debug-shard-2qk-headless.default.svc.cluster.local,fdb-cl-debug-shard-2qk-1.fdb-cl-debug-shard-2qk-headless.default.svc.cluster.local,fdb-cl-debug-shard-fgt-0.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local,fdb-cl-debug-shard-fgt-1.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local,fdb-cl-debug-shard-r7s-0.fdb-cl-debug-shard-r7s-headless.default.svc.cluster.local,fdb-cl-debug-shard-r7s-1.fdb-cl-debug-shard-r7s-headless.default.svc.cluster.local"
        The output should include "CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE=fdb-cl-debug-shard-fgt-0,fdb-cl-debug-shard-fgt-1"
        The output should include "CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=fdb-cl-debug-shard-fgt-0.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local,fdb-cl-debug-shard-fgt-1.fdb-cl-debug-shard-fgt-headless.default.svc.cluster.local"
        The output should include "ALL_SHARDS_COMPONENT_LIST=shard-fgt,shard-2qk,shard-r7s"
        The output should include "ALL_SHARDS_UNDELETED_COMPONENT_LIST=shard-fgt,shard-2qk,shard-r7s"
      End
    End

    Context "when shardRemove identifies the deleted shard"
      init_environment_and_print_shard_remove_vars() {
        init_environment
        echo "ALL_SHARDS_COMPONENT_LIST=$ALL_SHARDS_COMPONENT_LIST"
        echo "ALL_SHARDS_DELETING_COMPONENT_LIST=$ALL_SHARDS_DELETING_COMPONENT_LIST"
        echo "ALL_SHARDS_UNDELETED_COMPONENT_LIST=$ALL_SHARDS_UNDELETED_COMPONENT_LIST"
      }

      setup() {
        unset ALL_SHARDS_COMPONENT_LIST
        unset ALL_SHARDS_DELETING_COMPONENT_LIST
        unset ALL_SHARDS_UNDELETED_COMPONENT_LIST
        export KB_REMOVE_SHARD_NAME="98x"
        export CURRENT_SHARD_COMPONENT_NAME="falkordb-sharding-shard-98x"
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-98x:shard-98x,shard-7hy:shard-7hy,shard-jwl:shard-jwl,shard-kpl:shard-kpl"
        export CURRENT_SHARD_POD_NAME_LIST="falkordb-sharding-shard-98x-0,falkordb-sharding-shard-98x-1"
        export CURRENT_SHARD_POD_FQDN_LIST="falkordb-sharding-shard-98x-0.falkordb-sharding-shard-98x-headless.default.svc.cluster.local,falkordb-sharding-shard-98x-1.falkordb-sharding-shard-98x-headless.default.svc.cluster.local"
      }
      Before "setup"

      un_setup() {
        unset KB_REMOVE_SHARD_NAME
        unset CURRENT_SHARD_COMPONENT_NAME
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset ALL_SHARDS_COMPONENT_SHORT_NAMES
        unset CURRENT_SHARD_POD_NAME_LIST
        unset CURRENT_SHARD_POD_FQDN_LIST
        unset ALL_SHARDS_COMPONENT_LIST
        unset ALL_SHARDS_DELETING_COMPONENT_LIST
        unset ALL_SHARDS_UNDELETED_COMPONENT_LIST
      }
      After "un_setup"

      It "derives deleting and undeleted component lists from KB_REMOVE_SHARD_NAME"
        When call init_environment_and_print_shard_remove_vars
        The status should be success
        The output should include "ALL_SHARDS_COMPONENT_LIST=shard-98x,shard-7hy,shard-jwl,shard-kpl"
        The output should include "ALL_SHARDS_DELETING_COMPONENT_LIST=shard-98x"
        The output should include "ALL_SHARDS_UNDELETED_COMPONENT_LIST=shard-7hy,shard-jwl,shard-kpl"
      End
    End
  End

  Describe "init_other_components_and_pods_info()"
    It "initializes other components and pods info correctly"
      export ALL_SHARDS_COMPONENT_LIST="component1,component2,component3"
      export ALL_SHARDS_DELETING_COMPONENT_LIST="component2"
      export ALL_SHARDS_UNDELETED_COMPONENT_LIST="component1,component3"
      export ALL_SHARDS_POD_FQDN_LIST_COMBINED="component1-0.component1-headless.kb-system.svc.cluster.local,component2-0.component2-headless.kb-system.svc.cluster.local,component3-0.component3-headless.kb-system.svc.cluster.local,component3-1.component3-headless.kb-system.svc.cluster.local"
      export CLUSTER_NAMESPACE="kb-system"
      export CLUSTER_DOMAIN="cluster.local"
      export SERVICE_PORT="6379"

      When call init_other_components_and_pods_info "component1" "$ALL_SHARDS_POD_FQDN_LIST_COMBINED" "$ALL_SHARDS_COMPONENT_LIST" "$ALL_SHARDS_DELETING_COMPONENT_LIST" "$ALL_SHARDS_UNDELETED_COMPONENT_LIST"
      The status should be success
      The output should include "other_components: component2 component3"
      The output should include "other_deleting_components: component2"
      The output should include "other_undeleted_components: component3"
      The output should include "other_undeleted_component_pod_names: component3-0 component3-1"
      The output should include "other_undeleted_component_nodes: component3-0.component3-headless.kb-system.svc.cluster.local:6379 component3-1.component3-headless.kb-system.svc.cluster.local:6379"
    End
  End

  Describe "find_exist_available_node()"
    get_cluster_info() {
      case "$1" in
        isolated) printf 'cluster_state:fail\ncluster_known_nodes:1\ncluster_slots_assigned:0\n' ;;
        broken) return 1 ;;
        healthy) printf 'cluster_state:ok\ncluster_known_nodes:8\ncluster_slots_assigned:16384\n' ;;
        *) printf 'cluster_state:fail\ncluster_known_nodes:8\ncluster_slots_assigned:%s\n' "$2" ;;
      esac
    }
    get_cluster_nodes_info() {
      [[ "$1" != unreadable ]] || return 1
      echo "a $1:31001@41001,pod.svc myself,master - 0 0 1 connected 0-4095 [160->-b]"
    }

    It "uses the best assigned fail node with open slots and its advertised address"
      other_undeleted_component_nodes=(isolated:1 a:100 b:16384)
      When call find_exist_available_node
      The status should be success
      The output should eq "b:31001"
    End

    It "prefers a healthy member"
      other_undeleted_component_nodes=(a:16384 healthy:6379)
      When call find_exist_available_node
      The output should eq "healthy:31001"
      The status should be success
    End

    It "rejects isolated nodes and failed queries"
      other_undeleted_component_nodes=(broken:1 isolated:2 unreadable:3)
      When call find_exist_available_node
      The status should eq 1
      The output should be blank
    End
  End

  Describe "parse_host_ip_from_built_in_envs()"
    It "parses host IP from an explicit pod mapping"
      export ALL_SHARDS_POD_NAME_LIST_COMBINED="pod1,pod2,pod3"
      export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.0.0.1,10.0.0.2,10.0.0.3"
      When call parse_host_ip_from_built_in_envs "pod2" "$ALL_SHARDS_POD_NAME_LIST_COMBINED" "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
      The status should be success
      The output should eq "10.0.0.2"
    End

    It "exits with error when pod name not found"
      export ALL_SHARDS_POD_NAME_LIST_COMBINED="pod1,pod2,pod3"
      export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.0.0.1,10.0.0.2,10.0.0.3"
      When call parse_host_ip_from_built_in_envs "pod4" "$ALL_SHARDS_POD_NAME_LIST_COMBINED" "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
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

  Describe "get_scaling_nodes()"
    get_cluster_nodes_info() { echo "$snapshot"; return "${rc:-0}"; }
    snapshot=$'a a:1@2,a.svc myself,master - 0 0 1 connected 0-100\nb b:1@2,b.svc slave a 0 0 1 disconnected'

    It "keeps disconnected replicas in a valid snapshot"
      When call get_scaling_nodes a:1
      The status should be success
      The output should eq "$snapshot"
    End

    It "rejects failed reads even with partial output"
      rc=1
      When call get_scaling_nodes a:1
      The status should eq 1
    End

    It "rejects malformed links"
      snapshot=${snapshot/disconnected/unknown}
      When call get_scaling_nodes a:1
      The status should eq 1
      The output should not include disconnected
    End
  End

  Describe "init_current_comp_default_nodes_for_scale_out()"
    It "uses the configured host network port and announced IP"
      CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE=falkordb-shard-sxj-0
      CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=falkordb-shard-sxj-0.svc
      REDIS_CLUSTER_HOST_NETWORK_PORT=1050
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=shard-sxj:1050
      redis_config_get() {
        [[ "$#" == 4 && "$2" == 1050 && "$4" == "config get cluster-announce-ip" ]] || return 1
        printf 'cluster-announce-ip\n10.42.0.1\n'
      }
      When call init_current_comp_default_nodes_for_scale_out
      The status should be success
      The variable scale_out_shard_default_primary_node['falkordb-shard-sxj-0'] should eq "10.42.0.1:1050"
    End

    Context "when using advertised ports"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      parse_host_ip_from_built_in_envs() {
        case "$1" in
          "falkordb-shard-sxj-0")
            echo "10.42.0.1"
            ;;
          "falkordb-shard-sxj-1")
            echo "10.42.0.2"
            ;;
        esac
      }

      setup() {
        declare -gA scale_out_shard_default_primary_node
        declare -gA scale_out_shard_default_other_nodes
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
        export CURRENT_SHARD_ADVERTISED_PORT="falkordb-shard-sxj-0:31000,falkordb-shard-sxj-1:31001"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "initializes default nodes correctly when using advertised ports"
        When call init_current_comp_default_nodes_for_scale_out
        The status should be success
        The variable scale_out_shard_default_primary_node['falkordb-shard-sxj-0'] should equal "10.42.0.1:31000"
        The variable scale_out_shard_default_other_nodes['falkordb-shard-sxj-1'] should equal "10.42.0.2:31001"
      End
    End

    Context "when not using advertised ports"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      get_target_pod_fqdn_from_pod_fqdn_vars() {
        case "$1" in
          "falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local")
            case "$2" in
              "falkordb-shard-sxj-0")
                echo "falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local"
                ;;
              "falkordb-shard-sxj-1")
                echo "falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
                ;;
            esac
            ;;
        esac
      }

      setup() {
        declare -gA scale_out_shard_default_primary_node
        declare -gA scale_out_shard_default_other_nodes
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes default nodes correctly when not using advertised ports"
        When call init_current_comp_default_nodes_for_scale_out
        The status should be success
        The variable scale_out_shard_default_primary_node['falkordb-shard-sxj-0'] should equal "falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local:6379"
        The variable scale_out_shard_default_other_nodes['falkordb-shard-sxj-1'] should equal "falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local:6379"
      End
    End

    Context "when failed to get ordinal of min lexicographical pod"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      extract_obj_ordinal() {
        return 1
      }

      setup() {
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
      }
      After "un_setup"

      It "exits with error when failed to get ordinal of min lexicographical pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Failed to get the ordinal of the min lexicographical pod falkordb-shard-sxj-0 in init_current_comp_default_nodes_for_scale_out"
      End
    End

    Context "when failed to get host ip of pod"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      extract_obj_ordinal() {
        case "$1" in
          "falkordb-shard-sxj-0")
            echo "0"
            ;;
          "falkordb-shard-sxj-1")
            echo "1"
            ;;
        esac
      }

      redis_config_get() {
        echo "cluster-announce-ip"
        echo ""
      }

      setup() {
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
        export CURRENT_SHARD_ADVERTISED_PORT="falkordb-shard-sxj-0:31000,falkordb-shard-sxj-1:31001"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when failed to get host ip of pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Failed to get host ip of pod falkordb-shard-sxj-0"
      End
    End

    Context "when advertised port not found for pod"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      extract_obj_ordinal() {
        case "$1" in
          "falkordb-shard-sxj-0")
            echo "0"
            ;;
          "falkordb-shard-sxj-1")
            echo "1"
            ;;
        esac
      }

      parse_host_ip_from_built_in_envs() {
        case "$1" in
          "falkordb-shard-sxj-0")
            echo "10.42.0.1"
            ;;
          "falkordb-shard-sxj-1")
            echo "10.42.0.2"
            ;;
        esac
      }

      setup() {
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE="falkordb-shard-sxj-0.falkordb-shard-sxj-headless.default.svc.cluster.local,falkordb-shard-sxj-1.falkordb-shard-sxj-headless.default.svc.cluster.local"
        export CURRENT_SHARD_ADVERTISED_PORT="falkordb-shard-sxj-0:31000"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset CURRENT_SHARD_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when advertised port not found for pod"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Advertised port not found for pod falkordb-shard-sxj-1"
      End
    End

    Context "when failed to get pod fqdn"
      min_lexicographical_order_pod() {
        echo "falkordb-shard-sxj-0"
      }

      extract_obj_ordinal() {
        case "$1" in
          "falkordb-shard-sxj-0")
            echo "0"
            ;;
          "falkordb-shard-sxj-1")
            echo "1"
            ;;
        esac
      }

      get_target_pod_fqdn_from_pod_fqdn_vars() {
        return 1
      }

      setup() {
        export CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE="falkordb-shard-sxj-0,falkordb-shard-sxj-1"
        export CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=""
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE
        unset CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to get pod fqdn"
        When run init_current_comp_default_nodes_for_scale_out
        The status should be failure
        The stderr should include "Error: Required environment variable CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE and CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE are not set when initializing current shard default nodes"
      End
    End
  End

  Describe "gen_initialize_redis_cluster_node()"
    Context "when is_primary is true and using advertised ports"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@falkordb-shard-98x-redis-advertised-0:32024,falkordb-shard-98x-redis-advertised-1:31318.shard-7hy@falkordb-shard-7hy-redis-advertised-0:32025,falkordb-shard-7hy-redis-advertised-1:31319.shard-jwl@falkordb-shard-jwl-redis-advertised-0:32026,falkordb-shard-jwl-redis-advertised-1:31320"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_ADVERTISED_PORT
      }
      After "un_setup"

      It "initializes primary nodes correctly when using advertised ports"
        When call gen_initialize_redis_cluster_node "true"
        The status should be success
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"] should equal "10.42.0.1:32024"
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"] should equal "10.42.0.3:32025"
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"] should equal "10.42.0.5:32026"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-0"] should equal "10.42.0.1:32024"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-7hy-0"] should equal "10.42.0.3:32025"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-jwl-0"] should equal "10.42.0.5:32026"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-7hy-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-jwl-1"] should be blank
      End
    End

    Context "when is_primary is false and using advertised ports"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@falkordb-shard-98x-redis-advertised-0:32024,falkordb-shard-98x-redis-advertised-1:31318.shard-7hy@falkordb-shard-7hy-redis-advertised-0:32025,falkordb-shard-7hy-redis-advertised-1:31319.shard-jwl@falkordb-shard-jwl-redis-advertised-0:32026,falkordb-shard-jwl-redis-advertised-1:31320"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_ADVERTISED_PORT
      }
      After "un_setup"

      It "initializes secondary nodes correctly when using advertised ports"
        When call gen_initialize_redis_cluster_node "false"
        The status should be success
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"] should equal "10.42.0.2:31318"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-7hy-1"] should equal "10.42.0.4:31319"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-jwl-1"] should equal "10.42.0.6:31320"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-1"] should equal "10.42.0.2:31318"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-7hy-1"] should equal "10.42.0.4:31319"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-jwl-1"] should equal "10.42.0.6:31320"
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-98x-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-7hy-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-jwl-0'] should be blank
      End
    End

    Context "when is_primary is true and not using advertised ports"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
        export SERVICE_PORT="6379"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes primary nodes correctly when not using advertised ports"
        When call gen_initialize_redis_cluster_node "true"
        The status should be success
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"] should equal "falkordb-shard-98x-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"] should equal "falkordb-shard-7hy-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"] should equal "falkordb-shard-jwl-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-0"] should equal "falkordb-shard-98x-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-7hy-0"] should equal "falkordb-shard-7hy-0.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-jwl-0"] should equal "falkordb-shard-jwl-0.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-7hy-1"] should be blank
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-jwl-1"] should be blank
      End
    End

    Context "when is_primary is false and not using advertised ports"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
        export SERVICE_PORT="6379"
        declare -gA initialize_redis_cluster_primary_nodes
        declare -gA initialize_redis_cluster_secondary_nodes
        declare -gA initialize_pod_name_to_advertise_host_port_map
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "initializes secondary nodes correctly when not using advertised ports"
        When call gen_initialize_redis_cluster_node "false"
        The status should be success
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"] should equal "falkordb-shard-98x-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-7hy-1"] should equal "falkordb-shard-7hy-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_secondary_nodes["falkordb-shard-jwl-1"] should equal "falkordb-shard-jwl-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-1"] should equal "falkordb-shard-98x-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-7hy-1"] should equal "falkordb-shard-7hy-1.namespace.svc.cluster.local:6379"
        The variable initialize_pod_name_to_advertise_host_port_map["falkordb-shard-jwl-1"] should equal "falkordb-shard-jwl-1.namespace.svc.cluster.local:6379"
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-98x-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-7hy-0'] should be blank
        The variable initialize_redis_cluster_primary_nodes['falkordb-shard-jwl-0'] should be blank
      End
    End

    Context "when failed to get ordinal of min lexicographical pod"
      extract_obj_ordinal() {
        return 1
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
      }
      After "un_setup"

      It "returns error when failed to get ordinal of min lexicographical pod"
        When call gen_initialize_redis_cluster_node "true"
        The status should be failure
        The error should include "Failed to get the ordinal of the min lexicographical pod falkordb-shard-7hy-0 in gen_initialize_redis_cluster_node"
      End
    End

    Context "when failed to get host ip of pod"
      redis_config_get() {
        echo "cluster-announce-ip"
        echo ""
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="falkordb-shard-98x-0.namespace.svc.cluster.local,falkordb-shard-98x-1.namespace.svc.cluster.local,falkordb-shard-7hy-0.namespace.svc.cluster.local,falkordb-shard-7hy-1.namespace.svc.cluster.local,falkordb-shard-jwl-0.namespace.svc.cluster.local,falkordb-shard-jwl-1.namespace.svc.cluster.local"
        export ALL_SHARDS_ADVERTISED_PORT="shard-98x@falkordb-shard-98x-redis-advertised-0:32024,redis-shar
d-98x-redis-advertised-1:31318.shard-7hy@falkordb-shard-7hy-redis-advertised-0:32025,falkordb-shard-7hy-redis-advertised-1:31319.shard-jwl@falkordb-shard-jwl-redis-advertised-0:32026,falkordb-shard-jwl-redis-advertised-1:31320"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_ADVERTISED_PORT
      }
      After "un_setup"

      It "exits with error when failed to get host ip of pod"
        When run gen_initialize_redis_cluster_node "true"
        The status should be failure
        The stderr should include "Failed to get host IP for pod: falkordb-shard-98x-0"
      End
    End

    Context "when failed to get all shard pod fqdns"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED=""
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns error when failed to get all shard pod fqdns"
        When call gen_initialize_redis_cluster_node "true"
        The status should be failure
        The error should include "Error: Required environment variable ALL_SHARDS_POD_NAME_LIST_COMBINED and ALL_SHARDS_POD_FQDN_LIST_COMBINED are not set when generating redis cluster nodes"
      End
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
    Context "when ALL_SHARDS_POD_NAME_LIST_COMBINED or ALL_SHARDS_POD_FQDN_LIST_COMBINED is empty"
      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED=""
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED=""
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
      }
      After "un_setup"

      It "exits with error when ALL_SHARDS_POD_NAME_LIST_COMBINED or ALL_SHARDS_POD_FQDN_LIST_COMBINED is empty"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Error: Required environment variable ALL_SHARDS_POD_NAME_LIST_COMBINED and ALL_SHARDS_POD_FQDN_LIST_COMBINED are not set when initializing redis cluster"
      End
    End

    Context "when failed to get primary nodes or primary nodes count is less than 3"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
      }
      After "un_setup"

      It "exits with error when failed to get primary nodes or primary nodes count is less than 3"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to get primary nodes or the primary nodes count is less than 3"
      End
    End

    Context "when failed to create falkordb cluster when initializing"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
      }

      check_initialize_nodes_ready() {
        return 0
      }

      create_redis_cluster() {
        return 1
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
      }
      After "un_setup"

      It "exits with error when failed to create falkordb cluster when initializing"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to create falkordb cluster when initializing"
      End
    End

    Context "when failed to check slots covered"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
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
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to check slots covered"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to create falkordb cluster when checking slots covered"
        The stdout should include "FalkorDB cluster initialized primary nodes successfully, cluster nodes: 10.42.0.5:6379 10.42.0.3:6379 10.42.0.1:6379"
      End
    End

    Context "when no secondary nodes to initialize"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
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
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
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
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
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
        initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"]="10.42.0.2:6379"
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      declare -gA initialize_pod_name_to_advertise_host_port_map
      initialize_pod_name_to_advertise_host_port_map=()

      It "exits with error when failed to find the mapping primary node for secondary node"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to find the mapping primary node for secondary node: falkordb-shard-98x-1"
        The stdout should include "FalkorDB cluster initialized primary nodes successfully, cluster nodes: 10.42.0.5:6379 10.42.0.3:6379 10.42.0.1:6379"
        The stdout should include "FalkorDB cluster check primary nodes slots covered successfully"
      End
    End

    Context "when failed to get the cluster id from cluster nodes of the mapping primary node"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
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
        initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"]="10.42.0.2:6379"
      }

      declare -gA initialize_pod_name_to_advertise_host_port_map
      initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-0"]="10.42.0.1:6379"

      get_cluster_id() {
        echo ""
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to get the cluster id from cluster nodes of the mapping primary node"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to get the cluster id from cluster nodes of the mapping primary node: 10.42.0.1:6379"
        The stdout should include "mapping_primary_fqdn: 10.42.0.1, mapping_primary_endpoint_with_port: 10.42.0.1:6379, mapping_primary_cluster_id: "
      End
    End

    Context "when failed to initialize the secondary node"
      gen_initialize_redis_cluster_primary_node() {
        declare -gA initialize_redis_cluster_primary_nodes
        initialize_redis_cluster_primary_nodes["falkordb-shard-98x-0"]="10.42.0.1:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-7hy-0"]="10.42.0.3:6379"
        initialize_redis_cluster_primary_nodes["falkordb-shard-jwl-0"]="10.42.0.5:6379"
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
        initialize_redis_cluster_secondary_nodes["falkordb-shard-98x-1"]="10.42.0.2:6379"
      }

      declare -gA initialize_pod_name_to_advertise_host_port_map
      initialize_pod_name_to_advertise_host_port_map["falkordb-shard-98x-0"]="10.42.0.1:6379"

      get_cluster_id() {
        echo "cluster_id_123"
      }

      secondary_replicated_to_primary() {
        return 1
      }

      setup() {
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="10.42.0.1,10.42.0.2,10.42.0.3,10.42.0.4,10.42.0.5,10.42.0.6"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "exits with error when failed to initialize the secondary node"
        When run initialize_redis_cluster
        The status should be failure
        The stderr should include "Failed to initialize the secondary node falkordb-shard-98x-1, secondary replicated output:"
        The stdout should include "mapping_primary_fqdn: 10.42.0.1, mapping_primary_endpoint_with_port: 10.42.0.1:6379, mapping_primary_cluster_id: cluster_id_123"
      End
    End
  End

  Describe "resumable shard scaling"
    CURRENT_SHARD_COMPONENT_NAME=db-shard-x
    CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-x
    CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE=db-shard-x-0,db-shard-x-1
    CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=db-shard-x-0.svc,db-shard-x-1.svc
    ALL_SHARDS_POD_FQDN_LIST_COMBINED=seed.svc,db-shard-x-0.svc,db-shard-x-1.svc
    ALL_SHARDS_POD_NAME_LIST_COMBINED=seed,db-shard-x-0,db-shard-x-1
    ALL_SHARDS_COMPONENT_LIST=shard-a,shard-b,shard-c,shard-x
    SERVICE_PORT=6379
    actions=""
    slots=3775
    open=11967
    master=yes
    replica=yes
    init_other_components_and_pods_info() { :; }
    find_exist_available_node() { echo seed:6379; }
    sync_acl_for_redis_cluster_shard() { :; }
    sleep_when_ut_mode_false() { actions+=" wait-$1"; }

    # The seed remains reachable even after del-node has shut down a pod.
    get_cluster_nodes_info() {
      [[ "$1:$2" == seed:6379 ]] || return 1
      echo "a a:1@2,db-shard-a-0.svc myself,master - 0 0 1 connected 4096-8191"
      echo "b b:1@2,db-shard-b-0.svc master - 0 0 1 connected 8192-12287"
      echo "c c:1@2,db-shard-c-0.svc ${third_role:-master} - 0 0 1 connected 12288-16383 ${spare:-}"
      if [[ "$master" == yes ]]; then
        local range=""
        if (( slots > 0 )); then range="0-$((slots-1))"; fi
        echo "x x:1@2,db-shard-x-${primary_ordinal:-0}.svc master - 0 0 1 connected $range"
      fi
      if [[ "$replica" == pending && ! -e "$replicated" ]]; then
        echo "r r:1@2,db-shard-x-${replica_ordinal:-1}.svc master - 0 0 1 connected ${replica_slots:-}"
      elif [[ "$replica" != no ]]; then
        echo "r r:1@2,db-shard-x-${replica_ordinal:-1}.svc slave x 0 0 1 ${link:-connected}"
      fi
    }
    check_slots_stable() {
      actions+=" check"
      open_slots_signature="$open"
      [[ -z "$open" ]]
    }
    fix_cluster_slots() {
      actions+=" fix-$open"
      open=${after_fix:-}
      slots=${fixed_slots:-$slots}
    }

    It "does not repair a changing signature"
      sleep_when_ut_mode_false() { open=11968; }
      When call ensure_cluster_slots_stable seed:6379
      The status should eq 1
      The variable actions should eq " check check"
    End

    It "rechecks the fix and refuses a persistent open slot"
      after_fix=11967
      When call ensure_cluster_slots_stable seed:6379
      The status should eq 1
      The variable actions should eq " check wait-3 check fix-11967 check"
    End

    Describe "scale_out_redis_cluster_shard()"
      scale_out_shard_primary_join_cluster() { actions+=" join"; master=yes; }
      secondary_replicated_to_primary() { actions+=" add-$1-$3"; replica=yes; }
      scale_out_shard_reshard() {
        actions+=" move-${4:-all}-$2-$3"
        [[ "${move_error:-}" != yes ]] || return 1
        slots=$((slots+$3))
        open=${after_move:-}
        if [[ -n "${round_down:-}" && "${4:-all}" == all ]]; then
          slots=$((slots-1))
          spare=4095
        fi
      }

      It "repairs slot 11967 before resuming a joined master from 3775 slots"
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable actions should eq " check wait-3 check fix-11967 check move-all-x-321 check"
      End

      It "recounts after repair and tops up a rounded move from a donor"
        fixed_slots=3776
        round_down=yes
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable actions should eq " check wait-3 check fix-11967 check move-all-x-320 move-c-x-1 check"
      End

      It "rejects a successful CLI exit with too few slots"
        scale_out_shard_reshard() { actions+=" short"; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable actions should include "short"
      End

      It "fails if a move leaves an open slot"
        after_move=110
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable actions should include "move-all-x-321 check"
      End

      It "waits only after adding a new primary and adds missing members"
        open=""
        master=no
        replica=no
        slots=0
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable actions should eq " check join wait-5 add-db-shard-x-1.svc:6379-x move-all-x-4096 check"
      End

      It "repairs a missing replica without moving slots at target"
        open=""
        replica=no
        slots=4096
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable actions should eq " check add-db-shard-x-1.svc:6379-x check"
      End

      Describe "interrupted replica join after MEET"
        open=""
        slots=0
        replica=pending
        replica_path() { replicated="$SHELLSPEC_TMPBASE/replicated-$SHELLSPEC_EXAMPLE_ID"; }
        BeforeEach "replica_path"
        redis-cli() {
          touch "$replicated"
          [[ "$*" == "-h db-shard-x-${replica_ordinal:-1}.svc -p 6379 CLUSTER REPLICATE x" ]] || return 1
          [[ "$actions" == " check" ]] || return 1
          echo "${replicate_reply:-OK}"
        }

        It "completes REPLICATE before moving slots to the default primary"
          When call scale_out_redis_cluster_shard
          The status should be success
          The path "$replicated" should be exist
          The variable actions should eq " check move-all-x-4096 check"
        End

        It "keeps a promoted owner and finishes rejoining pod zero"
          slots=3775
          primary_ordinal=1
          replica_ordinal=0
          When call scale_out_redis_cluster_shard
          The status should be success
          The path "$replicated" should be exist
          The variable actions should eq " check move-all-x-321 check"
        End

        It "does not migrate when REPLICATE returns an error with exit zero"
          replicate_reply="ERR rejected"
          When call scale_out_redis_cluster_shard
          The status should eq 1
          The path "$replicated" should be exist
          The variable actions should eq " check"
        End

        It "refuses two slot owners"
          slots=3775
          replica_slots=3775
          When call scale_out_redis_cluster_shard
          The status should eq 1
          The path "$replicated" should not be exist
          The variable actions should eq " check"
        End

        It "does not reconfigure a pod outside the expected membership"
          replica_ordinal=2
          When call scale_out_redis_cluster_shard
          The status should eq 1
          The path "$replicated" should not be exist
          The variable actions should eq " check"
        End
      End

      It "uses a promoted master and rejoins pod zero as a replica before resuming"
        open=""
        primary_ordinal=1
        replica_ordinal=0
        replica=no
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable actions should eq " check add-db-shard-x-0.svc:6379-x move-all-x-321 check"
      End

      It "rejects a replica still missing from the final snapshot"
        secondary_replicated_to_primary() { :; }
        replica=no
        slots=4096
        When call scale_out_redis_cluster_shard
        The status should eq 1
      End

      It "stops before joining if ACL synchronization fails"
        sync_acl_for_redis_cluster_shard() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable actions should be blank
      End

      It "stops when the primary cannot join"
        master=no
        scale_out_shard_primary_join_cluster() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable actions should not include move
      End

      It "stops when a replica cannot join"
        replica=no
        secondary_replicated_to_primary() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable actions should not include move
      End

      It "propagates failed migrations"
        move_error=yes
        When call scale_out_redis_cluster_shard
        The status should eq 1
      End
    End

    Describe "scale_in_redis_cluster_shard()"
      open=160
      slots=3936
      link=disconnected
      scale_in_shard_rebalance_to_zero() {
        actions+=" drain-$2-$slots"
        slots=${left:-0}
        open=${after_drain:-}
      }
      scale_in_shard_del_node() {
        actions+=" del-$2"
        if [[ "$2" == r ]]; then replica=no; else master=no; fi
      }

      It "repairs slot 160, drains 3936 slots and removes the replica first"
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable actions should eq " check wait-3 check fix-160 check drain-x-3936 check del-r del-x check"
      End

      It "does not remove a master that still owns slots"
        left=1
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should not include del
      End

      It "does not delete with open slots after draining"
        after_drain=200
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should not include del
      End

      It "skips an already removed replica and an already drained master"
        open=""
        slots=0
        replica=no
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable actions should eq " check del-x check"
      End

      It "still checks stability when every member is gone"
        master=no
        replica=no
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable actions should eq " check wait-3 check fix-160 check"
      End

      It "protects three remaining healthy slot owners"
        third_role=master,fail?
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should not include drain
        The variable actions should not include del
      End

      It "rejects a failed read after draining instead of treating it as zero"
        scale_in_shard_rebalance_to_zero() { get_cluster_nodes_info() { return 1; }; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should not include del
      End

      It "rejects missing seeds"
        find_exist_available_node() { echo ""; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should be blank
      End

      It "propagates rebalance errors in a conditional"
        scale_in_shard_rebalance_to_zero() { return 1; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should not include del
      End

      It "stops when replica deletion fails"
        scale_in_shard_del_node() { actions+=" failed-$2"; return 1; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable actions should include failed-r
        The variable actions should not include failed-x
      End

      It "verifies disappearance after del-node returns success"
        scale_in_shard_del_node() { :; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
      End
    End
  End

  Describe "initialize_or_scale_out_redis_cluster()"
    ALL_SHARDS_POD_FQDN_LIST_COMBINED=seed.svc
    ALL_SHARDS_POD_NAME_LIST_COMBINED=seed
    actions=""
    initialize_redis_cluster() { actions+=" create"; }
    scale_out_redis_cluster_shard() { actions+=" scale"; }
    sleep_random_second_when_ut_mode_false() { actions+=" wait-$1-$2"; }
    check_cluster_initialized() { actions+=" probe"; return "${state:-0}"; }

    It "avoids random sleep on reentry"
      When call initialize_or_scale_out_redis_cluster
      The status should be success
      The variable actions should eq " probe scale"
    End

    It "preserves jitter and checks again before creation"
      state=1
      When call initialize_or_scale_out_redis_cluster
      The status should be success
      The variable actions should eq " probe wait-10-1 probe create"
    End

    It "detects initialization by another component during jitter"
      state=1
      sleep_random_second_when_ut_mode_false() { state=0; }
      When call initialize_or_scale_out_redis_cluster
      The status should be success
      The variable actions should eq " probe probe scale"
    End

    It "propagates a failed initialization"
      state=1
      initialize_redis_cluster() { return 1; }
      When call initialize_or_scale_out_redis_cluster
      The status should eq 1
    End

    It "propagates a failed scale-out"
      scale_out_redis_cluster_shard() { return 1; }
      When call initialize_or_scale_out_redis_cluster
      The status should eq 1
    End

    It "does not create after an inconclusive probe"
      state=2
      When call initialize_or_scale_out_redis_cluster
      The status should eq 1
      The variable actions should eq " probe"
    End
  End

  Describe "sync_acl_for_redis_cluster_shard()"
    CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=db-shard-x-0.svc
    SERVICE_PORT=6379
    redis-cli() {
      case "$*" in
        "-h seed -p 6379 ACL LIST") echo "user alice on #confidential +get" ;;
        "-h db-shard-x-0.svc -p 6379 ACL SETUSER alice on #confidential +get") echo "${acl_reply:-OK}" ;;
        "-h db-shard-x-0.svc -p 6379 ACL SAVE") echo OK ;;
        *) return 1 ;;
      esac
    }

    It "reads rules from the selected cluster seed"
      When call sync_acl_for_redis_cluster_shard seed:6379
      The status should be success
      The output should be blank
    End

    It "fails on ACL errors without tracing or logging the rejected rule"
      traced_acl() ( set -x; sync_acl_for_redis_cluster_shard seed:6379; )
      acl_reply="ERR confidential"
      When call traced_acl
      The status should eq 1
      The output should be blank
      The error should not include confidential
    End
  End
End
