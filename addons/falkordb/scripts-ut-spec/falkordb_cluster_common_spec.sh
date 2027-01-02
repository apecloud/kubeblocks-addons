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
    get_cluster_info() { printf '%s\n' "$probe_reply"; return "${rc:-0}"; }

    It "recognizes an assigned cluster even when every node reports fail"
      probe_reply=$'cluster_state:fail\r\ncluster_known_nodes:8\r\ncluster_slots_assigned:16384\r'
      When call check_cluster_initialized a,b
      The status should be success
    End

    It "allows creation only when all nodes are isolated and empty"
      probe_reply=$'cluster_state:fail\ncluster_known_nodes:1\ncluster_slots_assigned:0'
      When call check_cluster_initialized a,b
      The status should eq 1
    End

    It "treats a partial response as unknown"
      probe_reply="cluster_state:ok"
      When call check_cluster_initialized a
      The status should eq 2
    End

    It "does not create on an empty response"
      probe_reply=""
      When call check_cluster_initialized a,b
      The status should eq 2
    End

    It "does not create on failed queries"
      probe_reply=""
      rc=1
      When call check_cluster_initialized a,b
      The status should eq 2
    End
  End

  Describe "build_redis_cluster_create_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds FalkorDB cluster create command without password"
        primary_nodes="172.0.0.1:6379 172.0.0.2:6379"

        When call build_redis_cluster_create_command "$primary_nodes"
        The output should eq "redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 --cluster-yes"
        The stderr should include "initialize cluster command: redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 --cluster-yes"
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

      It "builds FalkorDB cluster create command with password"
        primary_nodes="172.0.0.1:6379 172.0.0.2:6379"

        When call build_redis_cluster_create_command "$primary_nodes"
        The output should eq "redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 -a password --cluster-yes"
        The stderr should include "initialize cluster command: redis-cli  --cluster create 172.0.0.1:6379 172.0.0.2:6379 -a ******** --cluster-yes"
      End
    End
  End

  Describe "scaling CLI"
    redis-cli() {
      [[ "$*" == "$expected" ]] || return 90
      [[ "${REDISCLI_AUTH-unset}" == "${REDIS_DEFAULT_PASSWORD:-unset}" ]] || return 91
      echo "sensitive diagnostic" >&2
      return "${rc:-0}"
    }

    It "preserves failed cluster info status"
      expected="-h host -p 6379 cluster info"
      rc=17
      When call get_cluster_info host 6379
      The status should eq 17
    End

    It "preserves failed cluster nodes status"
      expected="-h host -p 6379 cluster nodes"
      rc=18
      When call get_cluster_nodes_info host 6379
      The status should eq 18
    End

    It "keeps the password out of CONFIG GET traces and arguments"
      REDIS_DEFAULT_PASSWORD='secret * pass'
      redis-cli() {
        [[ "$*" == "-h pod -p 1050 config get cluster-announce-ip" && "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
        printf 'cluster-announce-ip\n10.0.0.1\n'
      }
      traced_config() ( set -x; get_config_announce_ip pod 1050; )
      When call traced_config
      The status should be success
      The output should eq "10.0.0.1"
      The stderr should not include secret
    End

    It "unsets inherited credentials for passwordless connections"
      export REDISCLI_AUTH=stale
      REDIS_DEFAULT_PASSWORD=""
      expected="--cluster del-node seed:6379 id"
      When call scale_in_shard_del_node seed:6379 id
      The status should be success
      The variable REDISCLI_AUTH should eq stale
    End

    Context "TLS with a password"
      REDIS_CLI_TLS_CMD="--tls --cacert /ca.crt"
      REDIS_DEFAULT_PASSWORD='secret * pass'
      Parameters
        "scale_out_shard_primary_join_cluster" "new:1 seed:2" "add-node new:1 seed:2"
        "secondary_replicated_to_primary" "new:1 seed:2 id" "add-node new:1 seed:2 --cluster-slave --cluster-master-id id"
        "scale_out_shard_reshard" "seed:2 id 321" "reshard seed:2 --cluster-from all --cluster-to id --cluster-slots 321 --cluster-yes"
        "scale_out_shard_reshard" "seed:2 id 1 src" "reshard seed:2 --cluster-from src --cluster-to id --cluster-slots 1 --cluster-yes"
        "scale_in_shard_rebalance_to_zero" "seed:2 id" "rebalance seed:2 --cluster-weight id=0 --cluster-yes"
        "scale_in_shard_del_node" "seed:2 id" "del-node seed:2 id"
        "fix_cluster_slots" "seed:2" "fix seed:2 --cluster-yes"
      End

      traced_call() (
        local -a args
        read -ra args <<< "$2"
        set -x
        "$1" "${args[@]}"
      )

      It "runs $1 without exposing credentials in argv, diagnostics or xtrace"
        expected="$REDIS_CLI_TLS_CMD --cluster $3"
        rc=19
        When call traced_call "$1" "$2"
        The status should eq 19
        The stderr should not include secret
        The stderr should not include sensitive
        The stdout should be blank
      End
    End
  End

  Describe "check_slots_stable()"
    redis-cli() {
      echo "[OK] All nodes agree about slots configuration."
      echo ">>> Check for open slots..."
      echo "$message"
      echo "[OK] All 16384 slots covered."
      return "${check_rc:-0}"
    }

    It "ignores the progress line"
      message=""
      When call check_slots_stable seed:6379
      The status should be success
    End

    It "extracts the open slot signature despite full coverage and exit 1"
      message="[WARNING] The following slots are open: 11967."
      check_rc=1
      When call check_slots_stable seed:6379
      The status should eq 1
      The variable open_slots_signature should eq "$message"
    End

    It "does not trust healthy output on a failed command"
      message=""
      check_rc=1
      When call check_slots_stable seed:6379
      The status should eq 1
      The variable open_slots_signature should be blank
    End

    It "rejects incomplete checks"
      redis-cli() { echo "[OK] All 16384 slots covered."; }
      When call check_slots_stable seed:6379
      The status should eq 1
      The variable open_slots_signature should be blank
    End

    Context "non-repairable errors"
      Parameters
        "[ERR] unreachable"
        "[WARNING] missing slots"
        "Node a replied with error: NOAUTH"
        "Could not connect to Redis"
        "SSL_connect failed"
        "error:0A000086:SSL routines"
        "Connection refused"
      End
      It "disallows repair on '$1' even with an open slot"
        message="$1"$'\n'"[WARNING] Node a has slots in migrating state 160."
        open_slots_signature=stale
        When call check_slots_stable seed:6379
        The status should eq 1
        The variable open_slots_signature should be blank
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

  Describe "slot parsing"
    Parameters
      "2-1"
      "0-16384"
      "bad"
    End
    It "rejects invalid ownership $1"
      When call count_node_slots "a a:1 master - 0 0 0 connected $1" a
      The status should eq 1
    End

    It "only selects healthy donors with surplus"
      nodes=$'a a:1 master - 0 0 0 connected 1-5\nb b:1 master,fail? - 0 0 0 connected 6-15\nc c:1 master - 0 0 0 connected 16-22'
      When call select_reshard_source "$nodes" a 5
      The output should eq "c 2"
      The status should be success
    End
  End
End
