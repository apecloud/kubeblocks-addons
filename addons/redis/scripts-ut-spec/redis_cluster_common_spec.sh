# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster_common_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster Common Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh

  init() {
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "get_all_shards_components()"
    Context "when ALL_SHARDS_COMPONENT_SHORT_NAMES is not set"
      It "returns 1 when ALL_SHARDS_COMPONENT_SHORT_NAMES is not set"
        When call get_all_shards_components
        The status should be failure
        The stderr should include "Error: Required environment variable ALL_SHARDS_COMPONENT_SHORT_NAMES is not set."
      End
    End

    Context "when ALL_SHARDS_COMPONENT_SHORT_NAMES is set"
      setup() {
        export ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-98x:shard-98x,shard-cq7:shard-cq7,shard-hy7:shard-hy7"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_COMPONENT_SHORT_NAMES
      }
      After "un_setup"

      It "returns all shard components"
        When call get_all_shards_components
        The status should be success
        The output should eq "shard-98x,shard-cq7,shard-hy7"
      End
    End
  End

  Describe "get_all_shards_pods()"
    setup() {
      export ALL_SHARDS_POD_NAME_LIST_SHARD_98X="redis-shard-98x-0,redis-shard-98x-1"
      export ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7="redis-shard-cq7-0,redis-shard-cq7-1"
      export ALL_SHARDS_POD_NAME_LIST_SHARD_HY7="redis-shard-hy7-0,redis-shard-hy7-1"
    }
    Before "setup"

    un_setup() {
      unset ALL_SHARDS_POD_NAME_LIST_SHARD_98X
      unset ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7
      unset ALL_SHARDS_POD_NAME_LIST_SHARD_HY7
    }
    After "un_setup"

    It "returns all shard pods"
      When call get_all_shards_pods
      The status should be success
      The output should eq "redis-shard-98x-0,redis-shard-98x-1,redis-shard-cq7-0,redis-shard-cq7-1,redis-shard-hy7-0,redis-shard-hy7-1"
    End
  End

  Describe "get_all_shards_pod_fqdns()"
    setup() {
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_98X="redis-shard-98x-0.redis-shard-98x-headless.default.cluster.local,redis-shard-98x-1.redis-shard-98x-headless.default.cluster.local"
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_CQ7="redis-shard-cq7-0.redis-shard-cq7-headless.default.cluster.local,redis-shard-cq7-1.redis-shard-cq7-headless.default.cluster.local"
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_HY7="redis-shard-hy7-0.redis-shard-hy7-headless.default.cluster.local,redis-shard-hy7-1.redis-shard-hy7-headless.default.cluster.local"
    }
    Before "setup"

    un_setup() {
      unset ALL_SHARDS_POD_FQDN_LIST_SHARD_98X
      unset ALL_SHARDS_POD_FQDN_LIST_SHARD_CQ7
      unset ALL_SHARDS_POD_FQDN_LIST_SHARD_HY7
    }
    After "un_setup"

    It "returns all shard pod FQDNs"
      When call get_all_shards_pod_fqdns
      The status should be success
      The output should eq "redis-shard-98x-0.redis-shard-98x-headless.default.cluster.local,redis-shard-98x-1.redis-shard-98x-headless.default.cluster.local,redis-shard-cq7-0.redis-shard-cq7-headless.default.cluster.local,redis-shard-cq7-1.redis-shard-cq7-headless.default.cluster.local,redis-shard-hy7-0.redis-shard-hy7-headless.default.cluster.local,redis-shard-hy7-1.redis-shard-hy7-headless.default.cluster.local"
    End
  End

  Describe "parse_advertised_svc_and_port()"
    It "parses advertised port from pod name and advertised ports"
      When call parse_advertised_svc_and_port "redis-shard-98x-0" "redis-shard-98x-advertised-0:6379,redis-shard-98x-advertised-1:6380"
      The status should be success
      The output should eq "6379"
    End

    It "returns 1 when advertised port not found"
      When call parse_advertised_svc_and_port "redis-shard-98x-2" "redis-shard-98x-advertised-0:6379,redis-shard-98x-advertised-1:6380"
      The status should be failure
    End
  End

  Describe "exact cluster node lookups"
    get_cluster_nodes_info() {
      %text
      #|primary 10.0.0.31:6379@16379,redis-shard-sxj-0.example,shard-id=abc master - 0 1 1 connected
      #|replica 11.2.3.4:6379@16379 slave primary 0 1 1 connected
      #|first 10.0.0.8:7001@17001 master - 0 1 1 connected
      #|second 10.0.0.8:7002@17002 master - 0 1 1 connected
      #|long 10.0.0.8:10500@20500 slave second 0 1 1 connected
      #|empty 10.42.0.228:31000@32000, master - 0 1 1 connected
      #|lost :0@0 noaddr,slave primary 0 1 1 disconnected
      #|lb lb.example:6379@16379 master - 0 1 1 connected
    }

    Context "valid fields"
      Parameters
        "primary" "primary"
        "10.0.0.31" "primary"
        "10.0.0.8:7001" "first"
        "redis-shard-sxj-0.example" "primary"
        "10.42.0.228:31000" "empty"
        "lb.example" "lb"
        "lb.example:6379" "lb"
        ":0" "lost"
      End

      It "returns only the node identified by $1"
        When call get_cluster_ids host 6379 "$1"
        The output should equal "$2"
      End
    End

    Context "partial addresses and unrelated fields"
      Parameters
        "10.0.0.3"
        "10.0.0.3:6379"
        "1.2.3.4"
        "1.2.3.4:6379"
        "10.0.0.8:1050"
        "redis-shard-sxj-0"
        "shard-id=abc"
        ":6379"
      End

      It "does not select a node for $1"
        When call get_cluster_id host 6379 "$1"
        The output should be blank
      End
    End

    It "rejects an empty membership query"
      When call check_node_in_cluster host 6379 ""
      The status should be failure
    End

    It "rejects a matching node in a single-node view"
      get_cluster_nodes_info() { echo "only 10.0.0.3:6379@16379 myself,master - 0 1 1 connected"; }
      When call check_node_in_cluster host 6379 "10.0.0.3:6379"
      The status should be failure
    End
  End

  Describe "get_cluster_id()"
    It "gets cluster ID successfully"
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"node2 172.0.0.2:6379@16379 master - 0 1590000000000 2 connected 5461-10922"
        return 0
      }

      When call get_cluster_id "172.0.0.1" "6379"
      The status should be success
      The output should eq "node1"
    End

    It "returns 1 when failed to get cluster nodes info"
      get_cluster_nodes_info() {
        echo "Error"
        return 1
      }

      When call get_cluster_id "172.0.0.1" "6379"
      The status should be failure
      The stderr should include "Failed to get cluster nodes info in get_cluster_id"
    End

    It "returns only the first id when one pod has several stale ids in the cluster"
      get_cluster_nodes_info() {
        echo "oldid1 172.0.0.3:6379@16379 master - 0 1590000000000 3 connected"$'\n'"oldid2 172.0.0.3:6379@16379 master - 0 1590000000000 4 connected"$'\n'"node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"
        return 0
      }

      When call get_cluster_id "172.0.0.1" "6379" "172.0.0.3:6379"
      The status should be success
      # a multi-line id makes "cluster forget <id>" fail with "wrong number of arguments"
      The output should eq "oldid1"
    End
  End

  Describe "get_cluster_ids()"
    It "returns every stale id of the same pod"
      get_cluster_nodes_info() {
        echo "oldid2 172.0.0.3:6379@16379 master - 0 1590000000000 3 connected"$'\n'"oldid1 172.0.0.3:6379@16379 master - 0 1590000000000 4 connected"$'\n'"node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"
        return 0
      }

      When call get_cluster_ids "172.0.0.1" "6379" "172.0.0.3:6379"
      The status should be success
      The line 1 of output should eq "oldid1"
      The line 2 of output should eq "oldid2"
      The lines of output should eq 2
    End

    It "returns 1 when failed to get cluster nodes info"
      get_cluster_nodes_info() {
        echo "Error"
        return 1
      }

      When call get_cluster_ids "172.0.0.1" "6379" "172.0.0.3:6379"
      The status should be failure
      The stderr should include "Failed to get cluster nodes info in get_cluster_ids"
    End
  End

  Describe "check_slots_covered()"
    REDIS_CLI_TLS_CMD=""
    REDIS_DEFAULT_PASSWORD=""
    covered="[OK] All 16384 slots covered."
    open_slots="[WARNING] The following slots are open: 42"

    It "returns 0 for a healthy cluster without overwriting the caller's check"
      check="unchanged"
      redis-cli() { echo "$covered"; }

      When call check_slots_covered "172.16.0.2:6379" 6379
      The status should equal 0
      The variable check should equal "unchanged"
    End

    Parameters
      # expected status, CLI exit status, stdout, stderr, password
      2 1 "$covered" "$open_slots" ""
      2 0 "$covered" "Node A has slots in importing state 42" "test"
      2 1 "Node B has slots in migrating state 42. $covered" "" ""
      1 1 "Only 12288 slots covered" "$open_slots" ""
      1 1 "[ERR] Not all 16384 slots are covered by nodes." "" ""
      1 0 "$covered" "[ERR] Nodes disagree" ""
      1 1 "$open_slots $covered" "[ERR] Nodes disagree" "test"
      1 1 "" "Could not connect to Redis: Connection refused" ""
      1 1 "M: 172.16.0.2:6379 slots: (0 slots) master" "" ""
      1 0 "" "" ""
      1 1 "$covered" "" ""
      1 137 "$covered" "$open_slots" ""
    End

    It "returns $1 for '$3' with '$4' and CLI status $2"
      cli_output="$3"
      cli_error="$4"
      cli_status="$2"
      REDIS_DEFAULT_PASSWORD="$5"
      redis-cli() {
        echo "$cli_output"
        echo "$cli_error" >&2
        return "$cli_status"
      }

      When call check_slots_covered "172.16.0.2:6379" 6379
      The status should equal "$1"
      The stderr should not equal ""
    End
  End

  Describe "fix_cluster_slots()"
      setup() {
        export REDIS_DEFAULT_PASSWORD=""
        export REDIS_CLI_TLS_CMD=""
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
        unset REDIS_CLI_TLS_CMD
      }
      After "un_setup"

      redis-cli() {
        echo "$*"
        if ! read -r answer; then
          echo "EOF"
        fi
        return "${fix_status:-0}"
      }

      It "repairs open slots without automatic confirmation"
        Data "yes"
        When call fix_cluster_slots "redis-0:6379" "6379"
        The status should be success
        The line 1 of stdout should eq "--cluster fix redis-0:6379 -p 6379"
        The line 2 of stdout should eq "EOF"
        The stderr should include "fix Redis Cluster slots command: redis-cli"
      End

      It "propagates authenticated fix failure without automatic confirmation"
        REDIS_DEFAULT_PASSWORD="password"
        fix_status=1
        Data "yes"
        When call fix_cluster_slots "redis-0:6379" "6379"
        The status should equal 1
        The line 1 of stdout should eq "--cluster fix redis-0:6379 -p 6379 -a password"
        The line 2 of stdout should eq "EOF"
        The stderr should include "-a ********"
        The stderr should not include "password"
        The stderr should include "Failed to fix Redis Cluster slots"
      End
    End

  Describe "get_cluster_announce_ip()"
    It "gets cluster announce IP successfully"
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"node2 172.0.0.2:6379@16379 master - 0 1590000000000 2 connected 5461-10922"
        return 0
      }

      When call get_cluster_announce_ip "172.0.0.1" "6379"
      The status should be success
      The output should eq "172.0.0.1"
    End

    It "returns 1 when failed to get cluster nodes info"
      get_cluster_nodes_info() {
        echo "Error"
        return 1
      }

      When call get_cluster_announce_ip "172.0.0.1" "6379"
      The status should be failure
      The stderr should include "Failed to get cluster nodes info in get_cluster_announce_ip"
    End
  End

  Describe "check_node_in_cluster()"
    It "returns 0 when node exists in the cluster"
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"node2 172.0.0.2:6379@16379 master - 0 1590000000000 2 connected 5461-10922"
        return 0
      }

      When call check_node_in_cluster "172.0.0.1" "6379" "node1"
      The status should be success
    End

    It "returns 1 when node does not exist in the cluster"
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"node2 172.0.0.2:6379@16379 master - 0 1590000000000 2 connected 5461-10922"
        return 0
      }

      When call check_node_in_cluster "172.0.0.1" "6379" "node3"
      The status should be failure
    End

    It "returns 1 when failed to get cluster nodes info"
      get_cluster_nodes_info() {
        echo "Error"
        return 1
      }

      When call check_node_in_cluster "172.0.0.1" "6379" "node1"
      The status should be failure
      The stderr should include "Failed to get cluster nodes info in check_node_in_cluster"
    End
  End

  Describe "check_cluster_initialized()"
    Context "returns 0 when cluster is initialized"
      get_cluster_info() {
        echo "cluster_state:ok"
        return 0
      }

      setup() {
        export KB_CLUSTER_POD_IP_LIST="172.0.0.1,172.0.0.2"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_IP_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns 0 when cluster is initialized"
        When call check_cluster_initialized "$KB_CLUSTER_POD_IP_LIST" "$SERVICE_PORT"
        The status should be success
        The output should include "Redis Cluster already initialized"
      End
    End

    Context "returns 1 when cluster is not initialized"
      get_cluster_info() {
        echo "cluster_state:fail"
        return 0
      }

      setup() {
        export KB_CLUSTER_POD_IP_LIST="172.0.0.1,172.0.0.2"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_IP_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns 1 when cluster is not initialized"
        When call check_cluster_initialized "$KB_CLUSTER_POD_IP_LIST" "$SERVICE_PORT"
        The status should be failure
        The stderr should include "Redis Cluster not initialized"
      End
    End

    Context "returns 1 when cluster_node_list or cluster_pod_name_list is empty"
      setup() {
        export KB_CLUSTER_POD_IP_LIST=""
        export KB_CLUSTER_POD_NAME_LIST=""
      }
      Before "setup"

      un_setup() {
        unset KB_CLUSTER_POD_IP_LIST
        unset KB_CLUSTER_POD_NAME_LIST
      }
      After "un_setup"

      It "returns 1 when cluster_node_list or cluster_pod_name_list is empty"
        When run check_cluster_initialized "$KB_CLUSTER_POD_IP_LIST" "$KB_CLUSTER_POD_NAME_LIST"
        The status should be failure
        The stderr should include "Error: Required environment variable cluster_pod_ip_list or cluster_pod_name_list is not set."
      End
    End
  End

  Describe "build_redis_cluster_create_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds Redis cluster create command without password"
        primary_nodes="172.0.0.1:6379 172.0.0.2:6379"

        When call build_redis_cluster_create_command "$primary_nodes"
        The output should eq "timeout 120 redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 --cluster-yes"
        The stderr should include "initialize cluster command: timeout 120 redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 --cluster-yes"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After "un_setup"

      It "builds Redis cluster create command with password"
        primary_nodes="172.0.0.1:6379 172.0.0.2:6379"

        When call build_redis_cluster_create_command "$primary_nodes"
        The output should eq "timeout 120 redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 -a password --cluster-yes"
        The stderr should include "initialize cluster command: timeout 120 redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 -a ******** --cluster-yes"
      End
    End
  End

  Describe "build_secondary_replicated_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds secondary replicated command without password"
        secondary_endpoint_with_port="172.0.0.3:6379"
        mapping_primary_endpoint_with_port="172.0.0.1:6379"
        mapping_primary_cluster_id="node1"

        When call build_secondary_replicated_command "$secondary_endpoint_with_port" "$mapping_primary_endpoint_with_port" "$mapping_primary_cluster_id"
        The output should eq "timeout 120 redis-cli  --cluster add-node 172.0.0.3:6379 172.0.0.1:6379 --cluster-slave --cluster-master-id node1"
        The stderr should include "initialize cluster secondary add-node command: timeout 120 redis-cli  --cluster add-node 172.0.0.3:6379 172.0.0.1:6379 --cluster-slave --cluster-master-id node1"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After "un_setup"

      It "builds secondary replicated command with password"
        secondary_endpoint_with_port="172.0.0.3:6379"
        mapping_primary_endpoint_with_port="172.0.0.1:6379"
        mapping_primary_cluster_id="node1"

        When call build_secondary_replicated_command "$secondary_endpoint_with_port" "$mapping_primary_endpoint_with_port" "$mapping_primary_cluster_id"
        The output should eq "timeout 120 redis-cli  --cluster add-node 172.0.0.3:6379 172.0.0.1:6379 --cluster-slave --cluster-master-id node1 -a password"
        The stderr should include "initialize cluster secondary add-node command: timeout 120 redis-cli  --cluster add-node 172.0.0.3:6379 172.0.0.1:6379 --cluster-slave --cluster-master-id node1 -a ********"
      End
    End
  End

  Describe "build_scale_out_shard_primary_join_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds scale out shard primary join command without password"
        scale_out_shard_default_primary_endpoint_with_port="172.0.0.4:6379"
        exist_available_node="172.0.0.2:6379"

        When call build_scale_out_shard_primary_join_command "$scale_out_shard_default_primary_endpoint_with_port" "$exist_available_node"
        The output should eq "timeout 120 redis-cli  --cluster add-node 172.0.0.4:6379 172.0.0.2:6379"
        The stderr should include "scale out shard primary add-node command: timeout 120 redis-cli  --cluster add-node 172.0.0.4:6379 172.0.0.2:6379"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After "un_setup"

      It "builds scale out shard primary join command with password"
        scale_out_shard_default_primary_endpoint_with_port="172.0.0.4:6379"
        exist_available_node="172.0.0.2:6379"

        When call build_scale_out_shard_primary_join_command "$scale_out_shard_default_primary_endpoint_with_port" "$exist_available_node"
        The output should eq "timeout 120 redis-cli  --cluster add-node 172.0.0.4:6379 172.0.0.2:6379 -a password"
        The stderr should include "scale out shard primary add-node command: timeout 120 redis-cli  --cluster add-node 172.0.0.4:6379 172.0.0.2:6379 -a ********"
      End
    End
  End

  Describe "build_reshard_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds reshard command without password"
        primary_node_with_port="172.0.0.1:6379"
        mapping_primary_cluster_id="node1"
        slots_per_shard="5461"

        When call build_reshard_command "$primary_node_with_port" "$mapping_primary_cluster_id" "$slots_per_shard"
        The output should eq "timeout 1800 redis-cli  --cluster reshard 172.0.0.1:6379 --cluster-from all --cluster-to node1 --cluster-slots 5461 --cluster-yes"
        The stderr should include "scale out shard reshard command: timeout 1800 redis-cli  --cluster reshard 172.0.0.1:6379 --cluster-from all --cluster-to node1 --cluster-slots 5461 --cluster-yes"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After "un_setup"

      It "builds reshard command with password"
        primary_node_with_port="172.0.0.1:6379"
        mapping_primary_cluster_id="node1"
        slots_per_shard="5461"

        When call build_reshard_command "$primary_node_with_port" "$mapping_primary_cluster_id" "$slots_per_shard"
        The output should eq "timeout 1800 redis-cli  --cluster reshard 172.0.0.1:6379 --cluster-from all --cluster-to node1 --cluster-slots 5461 -a password --cluster-yes"
        The stderr should include "scale out shard reshard command: timeout 1800 redis-cli  --cluster reshard 172.0.0.1:6379 --cluster-from all --cluster-to node1 --cluster-slots 5461 -a ******** --cluster-yes"
      End
    End
  End

  Describe "timeout fallback"
    run_without_timeout() {
      unset -f timeout
      PATH=/nonexistent source ../redis-cluster-scripts/redis-cluster-common.sh
      timeout "$@"
    }

    It "skips the foreground flag and duration"
      When call run_without_timeout --foreground 1800 echo rebalance
      The status should be success
      The output should eq "rebalance"
    End

    It "still skips a duration alone"
      When call run_without_timeout 120 echo create
      The status should be success
      The output should eq "create"
    End
  End

  Describe "build_rebalance_to_zero_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds rebalance to zero command without password"
        node_with_port="172.0.0.1:6379"
        node_cluster_id="node1"

        When call build_rebalance_to_zero_command "$node_with_port" "$node_cluster_id"
        The output should eq "timeout --foreground 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes "
        The stderr should include "set current component slot to 0 by rebalance command: timeout --foreground 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After "un_setup"

      It "builds rebalance to zero command with password"
        node_with_port="172.0.0.1:6379"
        node_cluster_id="node1"

        When call build_rebalance_to_zero_command "$node_with_port" "$node_cluster_id"
        The output should eq "timeout --foreground 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes -a password"
        The stderr should include "set current component slot to 0 by rebalance command: timeout --foreground 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes -a ********"
      End
    End
  End

  Describe "build_del_node_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      setup() {
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset SERVICE_PORT
      }
      After "un_setup"

      It "builds del node command without password"
        available_node="172.0.0.2:6379"
        node_to_del_cluster_id="node1"

        When call build_del_node_command "$available_node" "$node_to_del_cluster_id"
        The output should eq "timeout 120 redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379"
        The stderr should include "del node command: timeout 120 redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
        unset SERVICE_PORT
      }
      After "un_setup"

      It "builds del node command with password"
        available_node="172.0.0.2:6379"
        node_to_del_cluster_id="node1"

        When call build_del_node_command "$available_node" "$node_to_del_cluster_id"
        The output should eq "timeout 120 redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379 -a password"
        The stderr should include "del node command: timeout 120 redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379 -a ********"
      End
    End
  End

  Describe "build_acl_save_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      setup() {
        export SERVICE_PORT="1000"
      }
      Before "setup"

      un_setup() {
        unset SERVICE_PORT
      }
      It "builds acl save command without password"
        When call build_acl_save_command $SERVICE_PORT
        The output should eq "redis-cli  -h localhost -p 1000 acl save"
        The stderr should include "acl save command: redis-cli  -h localhost -p 1000 acl save"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password"
        export SERVICE_PORT="1000"
      }
      Before "setup"

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
        unset SERVICE_PORT
      }
      After "un_setup"

      It "builds acl save command with password"
        When call build_acl_save_command $SERVICE_PORT
        The output should eq "redis-cli  -h localhost -p 1000 -a password acl save"
        The stderr should include "acl save command: redis-cli  -h localhost -p 1000 -a ******** acl save"
      End
    End
  End

  Describe "forget_cluster_node()"
    timeout() {
      shift
      "$@"
    }

    setup() {
      export REDIS_DEFAULT_PASSWORD=""
      export REDIS_CLI_TLS_CMD=""
      export service_port="6379"
    }
    Before "setup"

    un_setup() {
      unset REDIS_DEFAULT_PASSWORD
      unset REDIS_CLI_TLS_CMD
      unset service_port
    }
    After "un_setup"

    It "fans the forget command out to every node of the cluster"
      redis-cli() {
        # $1..$n: -p 6379 --cluster call <endpoint> cluster forget <id>
        echo "OK"
      }

      When call forget_cluster_node "172.0.0.1:6379" "oldid1"
      The status should be success
      The output should include "forget node command: timeout 120 redis-cli  -p 6379 --cluster call 172.0.0.1:6379 cluster forget oldid1"
    End

    It "reports a failure when redis rejects the node id"
      redis-cli() {
        echo "ERR wrong number of arguments for 'cluster|forget' command" >&2
        return 1
      }

      When call forget_cluster_node "172.0.0.1:6379" "oldid1 oldid2"
      The status should be failure
      The stdout should include "forget node command: timeout 120 redis-cli"
      The stderr should include "Failed to forget node oldid1 oldid2"
    End

    It "does nothing when there is no node id to forget"
      When call forget_cluster_node "172.0.0.1:6379" ""
      The status should be success
      The stdout should eq ""
    End
  End

  Describe "forget_fail_node_when_cluster_is_ok()"
    setup() {
      export REDIS_DEFAULT_PASSWORD=""
      export REDIS_CLI_TLS_CMD=""
      export service_port="6379"
      forget_calls_file="$SHELLSPEC_TMPBASE/forget_calls.log"
      rm -f "$forget_calls_file"
      forget_cluster_node() {
        echo "$2" >> "$forget_calls_file"
        return 0
      }
    }
    Before "setup"

    It "forgets nodes whose flags contain fail"
      get_cluster_info_with_retry() {
        echo "cluster_state:ok"
      }
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"dead1 172.0.0.2:6379@16379 master,fail - 0 1590000000000 2 connected"$'\n'"dead2 172.0.0.3:6379@16379 slave,fail - 0 1590000000000 3 connected"
      }

      When call forget_fail_node_when_cluster_is_ok "172.0.0.1" "6379"
      The status should be success
      The stdout should include "Forgetting failed node dead1 (master,fail)"
      The contents of file "$forget_calls_file" should include "dead1"
      The contents of file "$forget_calls_file" should include "dead2"
      The contents of file "$forget_calls_file" should not include "node1"
    End

    It "does not forget a node in the pfail state"
      get_cluster_info_with_retry() {
        echo "cluster_state:ok"
      }
      get_cluster_nodes_info() {
        echo "node1 172.0.0.1:6379@16379 myself,master - 0 1590000000000 1 connected 0-5460"$'\n'"maybe 172.0.0.2:6379@16379 slave,fail? - 0 1590000000000 2 connected"
      }

      When call forget_fail_node_when_cluster_is_ok "172.0.0.1" "6379"
      The status should be success
      The path "$forget_calls_file" should not be exist
    End

    It "skips when the cluster state is not ok"
      get_cluster_info_with_retry() {
        echo "cluster_state:fail"
      }
      get_cluster_nodes_info() {
        echo "dead1 172.0.0.2:6379@16379 master,fail - 0 1590000000000 2 connected"
      }

      When call forget_fail_node_when_cluster_is_ok "172.0.0.1" "6379"
      The status should be success
      The stdout should include "Cluster state is not ok, skip forget fail node"
      The path "$forget_calls_file" should not be exist
    End
  End
End