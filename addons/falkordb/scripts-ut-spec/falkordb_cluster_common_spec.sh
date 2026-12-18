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

Describe "FalkorDB Cluster Common Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../falkordb-cluster-scripts/falkordb-cluster-common.sh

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
      export ALL_SHARDS_POD_NAME_LIST_SHARD_98X="falkordb-shard-98x-0,falkordb-shard-98x-1"
      export ALL_SHARDS_POD_NAME_LIST_SHARD_CQ7="falkordb-shard-cq7-0,falkordb-shard-cq7-1"
      export ALL_SHARDS_POD_NAME_LIST_SHARD_HY7="falkordb-shard-hy7-0,falkordb-shard-hy7-1"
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
      The output should eq "falkordb-shard-98x-0,falkordb-shard-98x-1,falkordb-shard-cq7-0,falkordb-shard-cq7-1,falkordb-shard-hy7-0,falkordb-shard-hy7-1"
    End
  End

  Describe "get_all_shards_pod_fqdns()"
    setup() {
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_98X="falkordb-shard-98x-0.falkordb-shard-98x-headless.default.cluster.local,falkordb-shard-98x-1.falkordb-shard-98x-headless.default.cluster.local"
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_CQ7="falkordb-shard-cq7-0.falkordb-shard-cq7-headless.default.cluster.local,falkordb-shard-cq7-1.falkordb-shard-cq7-headless.default.cluster.local"
      export ALL_SHARDS_POD_FQDN_LIST_SHARD_HY7="falkordb-shard-hy7-0.falkordb-shard-hy7-headless.default.cluster.local,falkordb-shard-hy7-1.falkordb-shard-hy7-headless.default.cluster.local"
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
      The output should eq "falkordb-shard-98x-0.falkordb-shard-98x-headless.default.cluster.local,falkordb-shard-98x-1.falkordb-shard-98x-headless.default.cluster.local,falkordb-shard-cq7-0.falkordb-shard-cq7-headless.default.cluster.local,falkordb-shard-cq7-1.falkordb-shard-cq7-headless.default.cluster.local,falkordb-shard-hy7-0.falkordb-shard-hy7-headless.default.cluster.local,falkordb-shard-hy7-1.falkordb-shard-hy7-headless.default.cluster.local"
    End
  End

  Describe "parse_advertised_svc_and_port()"
    It "parses advertised port from pod name and advertised ports"
      When call parse_advertised_svc_and_port "falkordb-shard-98x-0" "falkordb-shard-98x-advertised-0:6379,falkordb-shard-98x-advertised-1:6380"
      The status should be success
      The output should eq "6379"
    End

    It "returns 1 when advertised port not found"
      When call parse_advertised_svc_and_port "falkordb-shard-98x-2" "falkordb-shard-98x-advertised-0:6379,falkordb-shard-98x-advertised-1:6380"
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

    It "does not match pod-1 against pod-10"
      get_cluster_nodes_info() {
        echo "id0 a:6379@16379,pod-0.svc myself,master - 0 0 1 connected"
        echo "id1 b:6379@16379,pod-10.svc slave id0 0 0 1 connected"
      }
      When call check_node_in_cluster a 6379 pod-1
      The status should eq 1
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
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.0.0.1,172.0.0.2"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns 0 when cluster is initialized"
        When call check_cluster_initialized "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
        The status should be success
        The output should include "FalkorDB Cluster already initialized"
      End
    End

    Context "returns 1 when cluster is not initialized"
      get_cluster_info() {
        echo "cluster_state:fail"
        return 0
      }

      setup() {
        export ALL_SHARDS_POD_FQDN_LIST_COMBINED="172.0.0.1,172.0.0.2"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset ALL_SHARDS_POD_FQDN_LIST_COMBINED
        unset SERVICE_PORT
      }
      After "un_setup"

      It "returns 1 when cluster is not initialized"
        When call check_cluster_initialized "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
        The status should be failure
        The stderr should include "FalkorDB Cluster not initialized"
      End
    End

    Context "returns 1 when cluster_pod_fqdn_list is empty"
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

      It "returns 1 when cluster_pod_fqdn_list is empty"
        When run check_cluster_initialized "$ALL_SHARDS_POD_FQDN_LIST_COMBINED"
        The status should be failure
        The stderr should include "Error: Required environment variable cluster_pod_fqdn_list is not set."
      End
    End
  End

  Describe "cluster operations"
    setup_logs() {
      CLUSTER_OP_LOG_DIR=$(mktemp -d)
      REDIS_CLI_TLS_CMD="--tls --insecure"
      REDIS_DEFAULT_PASSWORD='test-only *[x]'
    }
    BeforeEach "setup_logs"
    cleanup_logs() { rm -rf "$CLUSTER_OP_LOG_DIR"; }
    AfterEach "cleanup_logs"

    timeout() {
      [[ "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]] || return 9
      echo "$*"
      echo "node is not empty" >&2
      return "${operation_rc:-0}"
    }

    traced_add() (
      set -ex
      secondary_replicated_to_primary pod:6379 seed:6379 node1
    )

    It "uses TLS and scoped auth, preserves stderr for rebuild and returns the real rc"
      operation_rc=7
      When call traced_add
      The status should eq 7
      The output should include "120 redis-cli --tls --insecure --cluster add-node pod:6379 seed:6379 --cluster-slave --cluster-master-id node1"
      The output should include "node is not empty"
      The output should not include "test-only"
      The stderr should not include "test-only"
      The contents of file "$CLUSTER_OP_LOG_DIR/falkordb-cluster-add-node.log" should not include "test-only"
    End

    It "redacts an echoed password from diagnostics and the log"
      timeout() { echo "diagnostic: $REDISCLI_AUTH" >&2; return 8; }
      When call traced_add
      The status should eq 8
      The output should include "diagnostic:"
      The output should not include "test-only"
      The stderr should not include "test-only"
      The contents of file "$CLUSTER_OP_LOG_DIR/falkordb-cluster-add-node.log" should not include "test-only"
    End

    It "does not pass credentials when passwordless"
      REDIS_DEFAULT_PASSWORD=""
      timeout() {
        [[ -z "${REDISCLI_AUTH:-}" ]] || return 1
        echo "$*"
      }
      When call scale_in_shard_del_node seed:6379 id1
      The status should be success
      The output should eq "120 redis-cli --tls --insecure --cluster del-node seed:6379 id1"
    End

    It "reports data operation timeouts"
      operation_rc=124
      When call fix_cluster_slots seed:6379
      The status should eq 124
      The output should include "1800 redis-cli --tls --insecure --cluster fix seed:6379 --cluster-yes"
      The stderr should include "timed out"
    End

    It "fails closed if timeout is unavailable"
      without_timeout() (
        unset -f timeout
        PATH=/nonexistent
        run_redis_cli_cluster_op 5 check --cluster check seed:6379
      )
      When call without_timeout
      The status should eq 1
      The stderr should include "timeout"
    End

    Context "operation arguments"
      Parameters
        scale_out_shard_primary_join_cluster "120" "add-node pod:6379 seed:6379" pod:6379 seed:6379
        scale_out_shard_reshard "1800" "reshard seed:6379 --cluster-from all --cluster-to id --cluster-slots 3648 --cluster-yes" seed:6379 id 3648
        scale_in_shard_rebalance_to_zero "1800" "rebalance seed:6379 --cluster-weight id=0 --cluster-yes" seed:6379 id
        scale_in_shard_del_node "120" "del-node seed:6379 id" seed:6379 id
      End
      It "passes the correct arguments and timeout for $1"
        When call "$1" "${@:4}"
        The status should be success
        The output should include "$2 redis-cli --tls --insecure --cluster $3"
      End
    End

    Describe "check_slots_stable()"
      timeout() {
        echo "$warning"
        # An early error must not disappear when the executor prints only the tail.
        for ((i=0; i<50; i++)); do echo "node $i"; done
        echo "[OK] All nodes agree about slots configuration."
        echo ">>> Check for open slots..."
        echo ">>> Check slots coverage..."
        echo "[OK] All 16384 slots covered."
        return "${operation_rc:-0}"
      }

      It "accepts the open slots progress line"
        When call check_slots_stable seed:6379
        The status should be success
        The output should include "[OK] All 16384 slots covered."
      End

      It "requires a positive agreement result"
        timeout() { echo "[OK] All 16384 slots covered."; }
        When call check_slots_stable seed:6379
        The status should eq 1
        The output should include "covered"
      End

      Context "strict checks"
        Parameters
          "[WARNING] The following slots are open: 5909"
          "[WARNING] Node a has slots in importing state 5909."
          "[WARNING] Node b has slots in migrating state 5909."
          "[ERR] Nodes disagree"
          "[WARNING] The following slots are missing: 5909"
          "Not all 16384 slots are covered by nodes."
        End
        It "rejects '$1' even with full coverage"
          warning=$1
          When call check_slots_stable seed:6379
          The status should eq 1
          The output should include "[OK] All 16384 slots covered."
        End
      End

      It "rejects a nonzero rc even with healthy output"
        operation_rc=1
        When call check_slots_stable seed:6379
        The status should eq 1
        The output should include "[OK] All 16384 slots covered."
        The stderr should include "status 1"
      End
    End
  End

  Describe "count_node_slots()"
    nodes=$'id1 a:6379 master - 0 0 1 connected 0-4 [3->-id2] 10 20-25 [5-<-id2] 30\r\nid2 b:6379 master - 0 0 2 connected\r'

    It "counts ranges and single slots, ignoring open slot markers and CRLF"
      When call count_node_slots "$nodes" id1
      The output should eq 13
      The status should be success
    End

    It "recognizes a master without slots"
      When call count_node_slots "$nodes" id2
      The output should eq 0
      The status should be success
    End

    It "does not confuse a missing ID with a zero slot count"
      When call count_node_slots "$nodes" id
      The status should eq 1
    End
  End

  Describe "cluster queries"
    redis-cli() { return 1; }

    Context "return codes"
      Parameters
        get_cluster_info
        get_cluster_nodes_info
      End
      It "propagates $1 failures"
        When call "$1" seed 6379
        The status should be failure
      End
    End

    It "does not leak credentials in advertised or host network queries"
      redis-cli() {
        [[ "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
        echo "$*"
      }
      query() (
        REDIS_DEFAULT_PASSWORD='test-only'
        set -x
        redis_config_get seed 6379 cluster-announce-ip
      )
      When call query
      The status should be success
      The output should eq "-h seed -p 6379 config get cluster-announce-ip"
      The stderr should not include "test-only"
    End

    It "does not disclose credentials on readiness failure"
      REDIS_DEFAULT_PASSWORD='test-only'
      When call check_redis_server_ready seed 6379
      The status should be failure
      The stderr should not include "test-only"
    End

    It "creates the initial cluster without leaking auth under xtrace"
      redis-cli() {
        [[ "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
        echo "$*"
      }
      create() (
        REDIS_DEFAULT_PASSWORD='test-only'
        set -x
        create_redis_cluster 'a:6379 b:6379 c:6379'
      )
      When call create
      The status should be success
      The output should eq "--cluster create a:6379 b:6379 c:6379 --cluster-yes"
      The stderr should not include "test-only"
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
        The output should eq "redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379"
        The stderr should include "del node command: redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379"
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
        The output should eq "redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379 -a password"
        The stderr should include "del node command: redis-cli  --cluster del-node 172.0.0.2:6379 node1 -p 6379 -a ********"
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
End
