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
      local state=fail known=6 assigned=1000
      case "$1" in
        unreachable) return 1 ;;
        standalone) known=1; state=ok ;;
        empty) assigned=0; state=ok ;;
        partial) assigned=200 ;;
        healthy|invalid) state=ok ;;
      esac
      printf 'cluster_state:%s\r\ncluster_known_nodes:%s\r\ncluster_slots_assigned:%s\r\n' "$state" "$known" "$assigned"
    }
    get_cluster_nodes_info() {
      if [[ "$1" == invalid ]]; then echo "ERR unavailable"; return; fi
      echo "id $1:31001@32001,$1.pod myself,master - 0 0 1 connected 0-199"
    }
    check_slots_covered() { return 1; }

    It "chooses the most assigned initialized node even during open slot recovery"
      other_undeleted_component_nodes=(unreachable:6379 standalone:6379 empty:6379 partial:6379 most:6379)
      When call find_exist_available_node
      The status should be success
      The output should eq "most:31001"
    End

    It "prefers a healthy node with a valid myself address"
      other_undeleted_component_nodes=(most:6379 invalid:6379 healthy:6379)
      When call find_exist_available_node
      The status should be success
      The output should eq "healthy:31001"
    End

    It "rejects unreachable nodes, standalone instances and invalid responses"
      other_undeleted_component_nodes=(unreachable:6379 standalone:6379 empty:6379 invalid:6379)
      When call find_exist_available_node
      The status should eq 1
      The output should be blank
    End
  End

  Describe "ensure_cluster_slots_stable()"
    setup_sampling() {
      CLUSTER_OP_LOG_DIR=$(mktemp -d)
      samples=0
      actions=""
      first="[WARNING] The following slots are open: 5909"
      second=$first
      third=""
      fix_rc=0
    }
    BeforeEach "setup_sampling"
    cleanup_sampling() { rm -rf "$CLUSTER_OP_LOG_DIR"; }
    AfterEach "cleanup_sampling"

    run_redis_cli_cluster_op() {
      actions+=" $2"
      if [[ "$2" == fix ]]; then return "$fix_rc"; fi
      local message
      samples=$((samples+1))
      case "$samples" in
        1) message=$first ;;
        2) message=$second ;;
        *) message=$third ;;
      esac
      {
        echo ">>> Performing Cluster Check (using node $5)"
        echo "[OK] All nodes agree about slots configuration."
        echo ">>> Check for open slots..."
        echo "$message"
        if [[ "$message" != *incomplete* ]]; then echo "[OK] All 16384 slots covered."; fi
      } > "$CLUSTER_OP_LOG_DIR/falkordb-cluster-check.log"
      if [[ -n "$message" ]]; then return "${check_rc:-1}"; fi
      return 0
    }

    It "passes a stable cluster without fix"
      first=""
      When call ensure_cluster_slots_stable seed:6379
      The status should be success
      The variable actions should eq " check"
    End

    It "accepts recovery during quiescence"
      second=""
      When call ensure_cluster_slots_stable seed:6379
      The status should be success
      The variable actions should eq " check check"
    End

    It "repairs only identical signatures, ignoring line order, and rechecks"
      importing="[WARNING] Node b has slots in importing state 5909."
      first="$first"$'\n'"$importing"
      second="$importing"$'\n'"$second"
      When call ensure_cluster_slots_stable seed:6379
      The status should be success
      The variable actions should eq " check check fix check"
    End

    Context "non-repairable errors"
      Parameters
        "Node a replied with error"
        "WRONGPASS invalid username-password pair"
        "WRONGPASS: invalid username-password pair"
        "NOAUTH"
        "NOAUTH Authentication required."
        "AUTH failed: WRONGPASS invalid username-password pair or user is disabled."
        "Node x replied with error: NOAUTH Authentication required."
        "Could not negotiate a TLS connection"
        "SSL_connect failed"
        "SSL_CTX_new failed"
        "certificate verify failed"
        "TLS error"
        "SSL:failure"
        "TLS handshake failed"
        "SSL alert"
        "Error: unexpected reply"
        "error:0A000086:SSL routines:unexpected reply"
        "Connection refused"
        "Connection timed out"
        "Server closed the connection"
        "Connection closed by server"
        "Could not connect"
        "[ERR] unreachable"
        "incomplete"
      End
      It "rejects $1 even when check returns success"
        check_rc=0
        first=$1
        When call ensure_cluster_slots_stable seed:6379
        The status should eq 1
        The variable actions should eq " check"
      End

      It "never repairs identical open slots alongside $1"
        first+=$'\n'"$1"
        second=$first
        When call ensure_cluster_slots_stable seed:6379
        The status should eq 1
        The variable actions should eq " check"
      End
    End

    Context "diagnostic words in node addresses"
      get_cluster_info() {
        printf 'cluster_state:ok\ncluster_known_nodes:6\ncluster_slots_assigned:16384\n'
      }
      get_cluster_nodes_info() {
        echo "id $1:$2@16379 myself,master - 0 0 1 connected 0-16383"
      }

      Parameters
        "fdb-noauth-shard-abc-0.default.svc"
        "fdb-wrongpass.lb.example.com"
        "NOAUTH.lb.example.com"
        "fdb-WRONGPASS"
        "NOAUTH"
        "fdb-tls-0.ssl-ns.svc-error"
        "tls-error.ssl.alert.connection-closed.svc"
        "fdb-ssl_connect.ssl_ctx.example.com"
        "error"
      End
      It "selects $1 as a healthy seed"
        other_undeleted_component_nodes=("$1:6379")
        When call find_exist_available_node
        The status should be success
        The output should eq "$1:6379"
      End

      It "accepts full coverage from $1"
        first=""
        When call check_slots_stable "$1:6379"
        The status should be success
        The variable actions should eq " check"
      End

      It "repairs repeated open slots on $1 and rechecks the same seed"
        first="[WARNING] Node $1:6379 has slots in importing state 5909."
        second=$first
        When call ensure_cluster_slots_stable "$1:6379"
        The status should be success
        The variable actions should eq " check check fix check"
      End
    End

    Context "other slot anomalies"
      Parameters
        "[WARNING] The following slots are open: 10449"
        "Node b replied with error"
        "NOAUTH Authentication required"
        "TLS: handshake failure"
        "Connection timed out"
        "[ERR] unreachable"
        "[WARNING] The following slots are missing: 1"
        "incomplete"
      End
      It "defers changing signatures and concurrent errors ($1)"
        second+=$'\n'"$1"
        When call ensure_cluster_slots_stable seed:6379
        The status should eq 1
        The variable actions should eq " check check"
      End
    End

    It "rejects a timed out sample even when it printed an open slot"
      check_rc=124
      When call ensure_cluster_slots_stable seed:6379
      The status should eq 1
      The variable actions should eq " check"
    End

    It "propagates fix failures"
      fix_rc=1
      When call ensure_cluster_slots_stable seed:6379
      The status should eq 1
      The variable actions should eq " check check fix"
    End

    It "rejects a repair which leaves open slots"
      third=$first
      When call ensure_cluster_slots_stable seed:6379
      The status should eq 1
      The variable actions should eq " check check fix check"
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

  Describe "get_current_shard_master_id()"
    CURRENT_SHARD_COMPONENT_NAME=fdb-shard-1
    nodes="m1 a:31000@32000,fdb-shard-10-0 master - 0 0 1 connected 0-123
m2 b:31000@32000,fdb-shard-1-0 master,fail? - 0 0 2 connected
m3 c:31000@32000,fdb-shard-1-2 master,fail - 0 0 3 connected
m4 d:31000@32000,fdb-shard-1-3.master slave m2 0 0 3 connected"

    It "ignores longer component names, failed masters and role text outside flags"
      When call get_current_shard_master_id "$nodes"
      The status should be success
      The output should be blank
    End

    It "recognizes a healthy master by FQDN with fail in the domain"
      nodes+=$'\n'"m5 e:31000@32000,fdb-shard-1-1.fail.svc myself,master - 0 0 4 connected"
      When call get_current_shard_master_id "$nodes"
      The status should be success
      The output should eq m5
    End
  End

  Describe "init_current_comp_default_nodes_for_scale_out()"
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

  Describe "shard lifecycle"
    setup_shard() {
      CURRENT_SHARD_COMPONENT_NAME=fdb-shard-1
      CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-1
      CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE=fdb-shard-1-0,fdb-shard-1-1
      CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=fdb-shard-1-0.svc,fdb-shard-1-1.svc
      ALL_SHARDS_COMPONENT_LIST=shard-10,shard-b,shard-c,shard-1
      ALL_SHARDS_POD_NAME_LIST_COMBINED="fdb-shard-10-0,fdb-shard-b-0,fdb-shard-c-0,$CURRENT_SHARD_POD_NAME_LIST_EFFECTIVE"
      ALL_SHARDS_POD_FQDN_LIST_COMBINED="seed.svc,b.svc,c.svc,$CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE"
      SERVICE_PORT=6379
      KB_ADD_SHARD_NAME=1
      seed=seed:31000
      operations=""
      slots=448
      primary=0
      replica=1
      moved=4096
      others="a seed:31000@32000,fdb-shard-10-0.svc myself,master - 0 0 1 connected 4096-8191
b b:6379@16379,fdb-shard-b-0.svc master - 0 0 2 connected 8192-12287
c c:6379@16379,fdb-shard-c-0.svc master - 0 0 3 connected 12288-16383"
    }
    BeforeEach "setup_shard"

    init_other_components_and_pods_info() { :; }
    find_exist_available_node() { echo "$seed"; }
    get_cluster_nodes_info() {
      [[ "$1:$2" == "$seed" ]] || return 1
      echo "$others"
      if [[ -n "$primary" ]]; then
        local range=""
        if (( slots > 0 )); then range="0-$((slots-1))"; fi
        echo "id$primary p:6379@16379,fdb-shard-1-$primary.svc master - 0 0 4 connected $range"
      fi
      if [[ -n "$replica" ]]; then
        echo "id$replica r:6379@16379,fdb-shard-1-$replica.svc slave id$primary 0 0 4 connected"
      fi
    }
    ensure_cluster_slots_stable() {
      operations+=" stable"
      return 0
    }
    check_slots_stable() {
      operations+=" check"
      return 0
    }
    scale_out_shard_primary_join_cluster() {
      operations+=" join($1,$2)"
      primary=0
    }
    secondary_replicated_to_primary() {
      operations+=" replicate($1,$2,$3)"
      if [[ "$primary" == 1 ]]; then replica=0; else replica=1; fi
    }
    scale_out_shard_reshard() {
      operations+=" move($2,$3)"
      slots=$moved
      moved=4096
      return "${move_rc:-0}"
    }
    scale_out_shard_reshard_from() {
      operations+=" topup($2,$3,$4)"
      slots=$((slots + $4))
      return "${topup_rc:-0}"
    }
    scale_in_shard_rebalance_to_zero() {
      operations+=" drain($2)"
      slots=${remaining:-0}
      return "${drain_rc:-0}"
    }
    scale_in_shard_del_node() {
      operations+=" delete($2)"
      if [[ "$2" == "id$replica" ]]; then replica=""; else primary=""; fi
      return "${delete_rc:-0}"
    }

    Describe "postProvision"
      It "only joins missing members, once across retries"
        primary=""
        replica=""
        repeat_provision() {
          scale_out_redis_cluster_shard && scale_out_redis_cluster_shard
        }
        When call repeat_provision
        The status should be success
        The variable operations should eq " stable join(fdb-shard-1-0.svc:6379,seed:31000) replicate(fdb-shard-1-1.svc:6379,seed:31000,id0)"
      End

      It "passes the host and port separately and skips an existing replica"
        check_node_in_cluster() {
          operations+=" member($1,$2,$3)"
          return 0
        }
        When call scale_out_redis_cluster_shard
        The status should be success
        The variable operations should include "member(seed,31000,fdb-shard-1-1)"
        The variable operations should not include "replicate"
        The variable operations should not include "move"
      End

      It "rejects missing topology"
        CURRENT_SHARD_COMPONENT_SHORT_NAME=""
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The stderr should include "CURRENT_SHARD_COMPONENT_SHORT_NAME"
      End

      It "propagates address resolution errors"
        init_current_comp_default_nodes_for_scale_out() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "rejects an empty primary map"
        init_current_comp_default_nodes_for_scale_out() { scale_out_shard_default_primary_node=(); }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "stops before joining if the cluster cannot be repaired"
        replica=""
        ensure_cluster_slots_stable() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "propagates primary join failures"
        primary=""
        replica=""
        scale_out_shard_primary_join_cluster() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable"
      End

      It "propagates replica join failures"
        replica=""
        secondary_replicated_to_primary() { return 1; }
        When call scale_out_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable"
      End
    End

    Describe "shard_add_redis_cluster_shard()"
      It "moves only the remaining 3648 slots regardless of replica counts"
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable move(id0,3648) stable"
      End

      It "counts after recovery of slot 5909 even if all members already joined"
        ensure_cluster_slots_stable() {
          if [[ "$slots" == 448 ]]; then slots=449; operations+=" fix"; fi
          return 0
        }
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " fix move(id0,3647)"
      End

      It "skips reshard after reaching the target"
        slots=4096
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable stable"
      End

      It "tops up a one slot rounding shortfall"
        moved=4095
        others=${others/4096-8191/4095-8191}
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable move(id0,3648) topup(a,id0,1) stable"
      End

      It "does not move more than the shortfall even with a larger surplus"
        moved=4095
        others=${others/4096-8191/4095-8192}
        others=${others/8192-12287/8193-12287}
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable move(id0,3648) topup(a,id0,1) stable"
      End

      It "fails if no other master has a positive surplus"
        moved=4095
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable move(id0,3648)"
      End

      It "does not reuse a stale master when it disappears after the bulk move"
        scale_out_shard_reshard() {
          operations+=" move($2,$3)"
          primary=""
        }
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable move(id0,3648)"
      End

      It "limits single-source top-ups to the number of masters plus one"
        moved=4095
        others=${others/4096-8191/4095-8191}
        scale_out_shard_reshard_from() { operations+=" topup"; }
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable move(id0,3648) topup topup topup topup topup stable"
      End

      It "converges from 57 to 58 shards in one action using the largest remaining surplus"
        slots=0
        topups=0
        ALL_SHARDS_COMPONENT_LIST=shard-1
        source_slots=()
        for ((i=0; i<57; i++)); do
          ALL_SHARDS_COMPONENT_LIST+=",shard-s$i"
          source_slots[i]=$((287 + (i < 25)))
        done

        # Give each source a disjoint range after the new master's slots.
        refresh_sources() {
          local i offset=$slots flags=myself,master
          others=""
          for ((i=0; i<57; i++)); do
            others+="s$i s$i:6379@16379,fdb-shard-s$i-0.svc $flags - 0 0 1 connected $offset-$((offset + source_slots[i] - 1))"$'\n'
            offset=$((offset + source_slots[i]))
            flags=master
          done
          (( offset == 16384 ))
        }
        refresh_sources

        scale_out_shard_reshard() {
          local i n
          [[ "$*" == "$seed id0 282" && "$slots" == 0 ]] || return 1
          for ((i=0; i<57; i++)); do
            # redis-cli rounds only the first source up.
            n=$(((source_slots[i] * $3 + (i == 0 ? 16383 : 0)) / 16384))
            source_slots[i]=$((source_slots[i] - n))
            slots=$((slots + n))
          done
          bulk_slots=$slots
          refresh_sources
        }
        scale_out_shard_reshard_from() {
          local count src n=$4
          [[ "$1" == "$seed" && "$3" == id0 && "$2" =~ ^s([0-9]+)$ ]] || return 1
          src=${BASH_REMATCH[1]}
          (( src < 57 && n > 0 && n <= 282 - slots && n <= source_slots[src] - 282 )) || return 1
          for count in "${source_slots[@]}"; do
            (( count <= source_slots[src] )) || return 1
          done
          source_slots[src]=$((source_slots[src] - n))
          slots=$((slots + n))
          topups=$((topups + 1))
          refresh_sources
        }

        When call shard_add_redis_cluster_shard
        The status should be success
        The variable bulk_slots should eq 229
        The variable topups should eq 29
        The variable slots should eq 282
        for count in "${source_slots[@]}"; do
          The value "$((count >= 282))" should eq 1
        done
      End

      Context "reshard errors"
        Parameters
          1
          124
        End
        It "propagates reshard failure $1"
          move_rc=$1
          When call shard_add_redis_cluster_shard
          The status should eq 1
          The variable operations should eq " stable move(id0,3648)"
        End
        It "stops at the first single-source failure $1"
          moved=4095
          others=${others/4096-8191/4095-8191}
          topup_rc=$1
          When call shard_add_redis_cluster_shard
          The status should eq 1
          The variable operations should eq " stable move(id0,3648) topup(a,id0,1)"
        End
      End

      It "requires a stable final check"
        ensure_cluster_slots_stable() { [[ "$slots" == 448 ]]; }
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " move(id0,3648)"
      End

      It "rejects a different target shard"
        KB_ADD_SHARD_NAME=shard-10
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "refuses a missing shard name"
        KB_ADD_SHARD_NAME=""
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "stops when a member query fails"
        check_node_in_cluster() { return 2; }
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "refreshes the master and slot count between rounds"
        scale_out_shard_reshard() {
          operations+=" move($2,$3)"
          primary=1
          replica=0
          slots=4095
          others=${others/4096-8191/4095-8191}
        }
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable move(id0,3648) topup(a,id1,1) stable"
      End

      It "refuses an empty seed"
        seed=""
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "repairs missing membership before migration"
        primary=""
        replica=""
        slots=0
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable join(fdb-shard-1-0.svc:6379,seed:31000) replicate(fdb-shard-1-1.svc:6379,seed:31000,id0) stable move(id0,4096) stable"
      End

      It "uses the promoted master for counting and migration"
        primary=1
        replica=0
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable move(id1,3648) stable"
      End

      It "joins a rebuilt pod-0 as a replica via the existing cluster"
        primary=1
        replica=""
        When call shard_add_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable replicate(fdb-shard-1-0.svc:6379,seed:31000,id1) stable move(id1,3648) stable"
      End

      It "refuses multiple healthy masters even if one has no slots"
        others+=$'\n'"id2 p2:6379@16379,fdb-shard-1-2 master - 0 0 5 connected"
        When call shard_add_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End
    End

    Describe "scale_in_redis_cluster_shard()"
      It "fails before rebalance without a seed"
        seed=""
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "does not interpret malformed output as deletion"
        get_cluster_nodes_info() { echo "ERR no cluster"; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable"
      End

      It "requires a valid myself line even if all target nodes are absent"
        primary=""
        replica=""
        others=${others/myself,master/master}
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable"
      End

      It "does not delete on a failed strict precheck"
        ensure_cluster_slots_stable() { return 1; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should be blank
      End

      It "repairs before draining and deletes replicas before the master"
        slots=473
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable drain(id0) delete(id1) delete(id0) check"
      End

      It "protects the last three slot-owning masters"
        others=${others% 12288-16383}
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable"
      End

      It "skips draining a master that is already empty"
        slots=0
        replica=""
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable delete(id0) check"
      End

      It "rechecks stability on reentry after deletion with only three masters left"
        replica=""
        primary=""
        When call scale_in_redis_cluster_shard
        The status should be success
        The variable operations should eq " stable check"
      End

      Context "unsuccessful draining"
        Parameters
          1 0
          124 0
          0 1
        End
        It "blocks deletion on rebalance rc=$1 or remaining slots=$2"
          drain_rc=$1
          remaining=$2
          When call scale_in_redis_cluster_shard
          The status should eq 1
          The variable operations should eq " stable drain(id0)"
        End
      End

      It "stops on the first delete error"
        delete_rc=1
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable drain(id0) delete(id1)"
      End

      It "requires all target IDs to disappear"
        scale_in_shard_del_node() { return 0; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable drain(id0)"
      End

      It "requires final slot stability"
        check_slots_stable() { return 1; }
        When call scale_in_redis_cluster_shard
        The status should eq 1
        The variable operations should eq " stable drain(id0) delete(id1) delete(id0)"
      End
    End
  End

  Describe "ACL synchronization"
    ALL_SHARDS_POD_FQDN_LIST_COMBINED=seed.svc
    CURRENT_SHARD_POD_FQDN_LIST_EFFECTIVE=pod.svc
    CURRENT_SHARD_POD_FQDN_LIST=pod.svc
    SERVICE_PORT=6379
    REDIS_DEFAULT_PASSWORD='test-only'
    get_cluster_info_with_retry() { echo "cluster_state:ok"; }
    redis-cli() {
      [[ "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
      case "$*" in
        *"ACL LIST") echo "$acl_fixture" ;;
        *"ACL SETUSER"*) echo "${setuser_result:-OK}" ;;
        *"ACL SAVE"*) echo OK ;;
        *) return 1 ;;
      esac
    }

    sync_with_options() (
      local rc=0 original
      set +e
      if [[ "$1" == traced ]]; then set -ex; fi
      original=$-
      sync_acl_for_redis_cluster_shard || rc=$?
      [[ "$-" == "$original" ]] || return 9
      set +x
      return "$rc"
    )

    Context "shell options"
      Parameters
        plain
        traced
      End
      It "preserves caller flags ($1) without exposing ACL data"
        acl_fixture='user test on #sensitive-hash ~* +get'
        When call sync_with_options "$1"
        The status should be success
        The output should not include "sensitive-hash"
        The stderr should not include "sensitive-hash"
        The stderr should not include "test-only"
      End
    End

    It "preserves flags when the rule list is empty"
      acl_fixture=""
      When call sync_with_options traced
      The status should be success
      The stderr should not include "test-only"
    End

    It "rejects a Redis error reply without printing the rule"
      setuser_result="ERR sensitive-hash"
      acl_fixture='user test on #sensitive-hash ~* +get'
      When call sync_with_options traced
      The status should eq 1
      The output should not include "sensitive-hash"
      The stderr should not include "sensitive-hash"
    End

    It "returns to the caller when ACL LIST fails"
      redis-cli() { return 1; }
      failed_list() {
        sync_acl_for_redis_cluster_shard || echo "returned"
      }
      When call failed_list
      The output should include "returned"
    End
  End

  Describe "initialize_or_scale_out_redis_cluster()"
    Context "when required environment variables are not set"
      setup() {
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED=""
        export ALL_SHARDS_POD_NAME_LIST_COMBINED=""
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
      }
      After "un_setup"

      It "exits with status 1 when required environment variables are not set"
        When run initialize_or_scale_out_redis_cluster
        The status should be failure
        The stderr should include "Error: Required environment variable ALL_SHARDS_POD_FQDN_LIST_COMBINED and ALL_SHARDS_POD_NAME_LIST_COMBINED and SERVICE_PORT is not set."
      End
    End

    Context "when FalkorDB Cluster is not initialized"
      check_cluster_initialized() {
        return 1
      }

      initialize_redis_cluster() {
        return 0
      }

      setup() {
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6"
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
      }
      After "un_setup"

      It "initializes FalkorDB Cluster successfully"
        When run initialize_or_scale_out_redis_cluster
        The status should be success
        The output should include "FalkorDB Cluster not initialized, initializing..."
        The output should include "FalkorDB Cluster initialized successfully"
      End
    End

    Context "when FalkorDB Cluster is already initialized"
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
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6"
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
      }
      After "un_setup"

      It "scales out FalkorDB Cluster shard successfully"
        When run initialize_or_scale_out_redis_cluster
        The status should be success
        The output should include "FalkorDB Cluster already initialized, scaling out the shard..."
        The output should include "FalkorDB Cluster scale out shard successfully"
      End
    End

    Context "when failed to initialize FalkorDB Cluster"
      check_cluster_initialized() {
        return 1
      }

      initialize_redis_cluster() {
        return 1
      }

      setup() {
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6"
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
      }
      After "un_setup"

      It "exits with status 1 when failed to initialize FalkorDB Cluster"
        When run initialize_or_scale_out_redis_cluster
        The status should be failure
        The stderr should include "Failed to initialize FalkorDB Cluster"
        The stdout should include "FalkorDB Cluster not initialized, initializing.."
      End
    End

    It "never creates a fresh cluster on an unreadable state"
      ALL_SHARDS_POD_FQDN_LIST_COMBINED=seed.svc
      ALL_SHARDS_POD_NAME_LIST_COMBINED=seed
      get_cluster_info_with_retry() { echo "ERR"; }
      initialize_redis_cluster() { echo "unexpected create"; }
      When call initialize_or_scale_out_redis_cluster
      The status should eq 1
      The output should not include "unexpected create"
    End

    It "stops if ACL synchronization fails"
      ALL_SHARDS_POD_FQDN_LIST_COMBINED=seed.svc
      ALL_SHARDS_POD_NAME_LIST_COMBINED=seed
      check_cluster_initialized() { return 0; }
      sync_acl_for_redis_cluster_shard() { return 1; }
      scale_out_redis_cluster_shard() { echo "unexpected join"; }
      When call initialize_or_scale_out_redis_cluster
      The status should eq 1
      The output should not include "unexpected join"
      The stderr should include "Failed to sync shard ACLs"
    End

    Context "when failed to scale out FalkorDB Cluster shard"
      sync_acl_for_redis_cluster_shard() { return 0; }
      check_cluster_initialized() {
        return 0
      }

      scale_out_redis_cluster_shard() {
        return 1
      }

      setup() {
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.42.0.1,172.42.0.2,172.42.0.3,172.42.0.4,172.42.0.5,172.42.0.6"
        export ALL_SHARDS_POD_NAME_LIST_COMBINED="falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-7hy-0,falkordb-shard-7hy-1,falkordb-shard-jwl-0,falkordb-shard-jwl-1"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset ALL_SHARDS_POD_NAME_LIST_COMBINED
      }
      After "un_setup"

      It "exits with status 1 when failed to scale out FalkorDB Cluster shard"
        When run initialize_or_scale_out_redis_cluster
        The status should be failure
        The stderr should include "Failed to scale out FalkorDB Cluster shard"
        The stdout should include "FalkorDB Cluster already initialized, scaling out the shard..."
      End
    End
  End
End
