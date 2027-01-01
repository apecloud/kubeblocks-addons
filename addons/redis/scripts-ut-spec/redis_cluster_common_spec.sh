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

    It "answers redis-cli cluster fix confirmation non-interactively"
      redis-cli() {
        local answer=""
        read -r answer || true
        [ "$answer" = "yes" ]
      }

      When call fix_cluster_slots "redis-0:6379" "6379"
      The status should be success
      The error should include "printf yes... | redis-cli"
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

  Describe "redis-cli exit status before restoring xtrace"
    redis-cli() { echo PONG; return 7; }

    Parameters
      check_redis_server_ready
      get_cluster_info
      get_cluster_nodes_info
    End

    It "rejects a failed $1 even with a nonempty reply"
      When call "$1" node 6379
      The status should eq 1
      The stderr should include "Failed to execute"
      The stdout should be blank
    End
  End

  Describe "bootstrap shard selection"
    It "sorts nonempty short names in the C locale"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-b:b,,shard-2:x,shard-10:y"
      sort() { [[ "$LC_ALL" == C ]] && command sort; }
      When call get_first_shard_component
      The output should eq "shard-10"
    End

    It "counts nonempty shard names independently of the pod count"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-b:b,:empty,shard-2:x,shard-10:y"
      When call get_all_shards_count
      The output should eq 3
    End

    It "refuses fewer than three shards"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="a:a,,b:b"
      When call get_all_shards_count
      The status should eq 1
      The stdout should be blank
    End
  End

  Describe "check_cluster_initialized()"
    get_cluster_info_with_retry() {
      local state=fail known=1 assigned=0 size=0
      case "$1" in
        fresh) ;;
        ready) state=ok known=6 assigned=16384 size=08 ;;
        down) return 1 ;;
        empty) return 0 ;;
        partial) known=3 ;;
        alone) assigned=1 ;;
        small) state=ok known=2 assigned=16384 size=2 ;;
        incomplete) state=ok known=3 assigned=16383 size=3 ;;
        unhealthy) known=3 assigned=16384 size=3 ;;
        invalid) state=unknown ;;
        bad-known) state=ok known=x assigned=16384 size=3 ;;
        bad-slots) assigned=0x ;;
        bad-size) size=x ;;
        missing) printf 'cluster_state:fail\ncluster_known_nodes:1\n'; return ;;
      esac
      printf 'cluster_state:%s\r\ncluster_known_nodes:%s\r\ncluster_slots_assigned:%s\r\ncluster_size:%s\r\n' \
        "$state" "$known" "$assigned" "$size"
    }

    It "accepts a healthy CRLF response despite earlier uncertain nodes"
      When call check_cluster_initialized "down,fresh,partial,ready"
      The status should eq 0
      The stdout should include "already initialized on ready"
      The stderr should include "Cannot probe Redis Cluster pod down"
    End

    It "stops probing immediately on a healthy response"
      When call check_cluster_initialized "ready,down"
      The status should eq 0
      The stdout should include "already initialized on ready"
      The stderr should be blank
    End

    It "allows initialization only when all pods are fresh"
      When call check_cluster_initialized "fresh,fresh"
      The status should eq 1
    End

    It "does not classify an empty pod list as fresh"
      When call check_cluster_initialized ""
      The status should eq 2
    End

    Context "incomplete topology or malformed probes"
      Parameters
        "down,fresh"
        "fresh,down"
        "fresh,empty"
        "fresh,missing"
        "partial"
        "alone"
        "small"
        "incomplete"
        "unhealthy"
        "invalid"
        "bad-known"
        "bad-slots"
        "bad-size"
      End

      It "defers initialization for '$1'"
        When call check_cluster_initialized "$1"
        The status should eq 2
        The stderr should not be blank
      End
    End
  End

  Describe "get_joined_primary_id()"
    get_cluster_info_with_retry() {
      case "$1" in
        down) return 1 ;;
        invalid) echo cluster_known_nodes:bad ;;
        fresh) echo cluster_known_nodes:1 ;;
        *) printf 'cluster_known_nodes:3\r\n' ;;
      esac
    }
    get_cluster_id() {
      case "$1" in
        id-error) return 1 ;;
        no-id) return 0 ;;
        *) echo primary ;;
      esac
    }
    count_node_slots() {
      case "$1" in
        zero) echo 0 ;;
        bad-slots) echo x ;;
        slot-error) echo 1; return 1 ;;
        *) echo 08 ;;
      esac
    }

    Parameters
      owner 0 primary
      fresh 0 ""
      zero 0 ""
      down 1 ""
      invalid 1 ""
      no-id 1 ""
      id-error 1 ""
      bad-slots 1 ""
      slot-error 1 ""
    End

    It "distinguishes '$1' from a confirmed slot owner"
      When call get_joined_primary_id "$1" 6379
      The status should eq "$2"
      The output should eq "$3"
      The stderr should not include "syntax error"
    End
  End

  Describe "bootstrap queries preserve xtrace"
    redis-cli() {
      case "$*" in
        "--tls -h fresh -p 7000 DBSIZE") [[ $REDISCLI_AUTH == "$REDIS_DEFAULT_PASSWORD" ]] || return 1; printf '0\r\n' ;;
        *"-h data -p 7001"*"DBSIZE") echo 4 ;;
        *"-h down -p 7001"*"DBSIZE") echo 0; return 7 ;;
        *) return 1 ;;
      esac
    }

    traced_query() {
      local ut_mode=false REDIS_DEFAULT_PASSWORD='query-secret' REDIS_CLI_TLS_CMD=--tls rc=0
      set -x
      "$@" || rc=$?
      [[ $- == *x* ]] || return 9
      set +x
      return "$rc"
    }

    untraced_query() {
      local ut_mode=false REDIS_DEFAULT_PASSWORD='query-secret' REDIS_CLI_TLS_CMD=--tls rc=0
      set +x
      "$@" || rc=$?
      [[ $- != *x* ]] || return 9
      return "$rc"
    }

    Context "DBSIZE"
      Parameters
        fresh:7000 0
        data:7001 1
        down:7001 1
      End

      It "requires a successful zero on every primary, including $1"
        When run traced_query check_initialize_nodes_empty fresh:7000 "$1"
        The status should eq "$2"
        The stdout should be blank
        The stderr should not include "query-secret"
        The stderr should include "$1"
      End

      It "leaves tracing disabled after checking $1"
        When run untraced_query check_initialize_nodes_empty fresh:7000 "$1"
        The status should eq "$2"
        The stdout should be blank
        The stderr should not include "query-secret"
      End
    End
  End

  Describe "batch replication checks"
    get_cluster_nodes_info() {
      printf 'r1 10.0.0.1:7001@17001,one,shard-id=x slave p1 0 1 1 connected\r\n'
      printf 'r2 10.0.0.1:7002@17002,,shard-id=y %s 0 1 1 connected\r\n' "$role"
      printf '%s\r\n' "$extra"
    }

    Parameters
      "one p1" "slave p2" "" 0
      "10.0.0.1:7001 p1" "myself,slave p2" "" 0
      "r1 p1" "slave p2" "" 0
      "missing p1" "slave p2" "" 1
      "shard-id=y p2" "slave p2" "" 1
      " p1" "slave p2" "" 1
      "one p1" "slave p1" "" 1
      "10.0.0.1:7002 p2" "slave p2" "" 1
      "one p1" "master -" "" 1
      "one p1" "slave,fail p2" "" 1
      "one p1" "fail?,slave p2" "" 1
      "one p1" "slave,handshake p2" "" 1
      "one p1" "slave,noaddr p2" "" 1
      "one p1" "slave p2" "r3 x:7003@17003,one slave p1 0 1 1 connected" 1
      "one p1" "slave p2" "r1 x:7003@17003 slave p1 0 1 1 connected" 1
      "r2 p2" "slave p2" "" 1
      "10.0.0.1 p2" "slave p2" "" 1
    End

    It "checks both replicas for '$1', '$2', extra row '$3'"
      role=$2 extra=$3
      When call check_initial_secondary_replication host 7000 "$1"$'\n10.0.0.1:7002 p2'
      The status should eq "$4"
    End
  End

  Describe "replication retry budget"
    check_initial_secondary_replication() { ((++attempts)); return 1; }
    sleep_when_ut_mode_false() { ((delay += $1)); }

    It "allows the initial read and 30 three-second retries"
      attempts=0 delay=0
      When call verify_secondaries_in_all_primaries "one p1" a:6379
      The status should eq 1
      The variable attempts should eq 31
      The variable delay should eq 90
      The stderr should include "a:6379"
    End

    It "cannot confirm replicas without an active primary"
      When call verify_secondaries_in_all_primaries "one p1"
      The status should eq 1
    End
  End

  Describe "fully joined replica query counts"
    cleanup_counts() { rm -f "$calls"; }
    After "cleanup_counts"

    Parameters
      redis-cluster-manage.sh 3 1
      redis-cluster-manage.sh 8 2
      redis-cluster6-manage.sh 3 1
      redis-cluster6-manage.sh 8 2
    End

    It "probes each primary once and reads S + N views in $1 with $2 primaries and $3 replicas each"
      if [[ $1 == redis-cluster6-manage.sh ]]; then
        __SOURCED__="$1" source ../redis-cluster-scripts/redis-cluster6-manage.sh
      else
        __SOURCED__="$1" source ../redis-cluster-scripts/redis-cluster-manage.sh
      fi
      ut_mode=true
      calls=$(mktemp)
      topology=""
      for ((i=1; i<=$2; i++)); do
        initialize_redis_cluster_primary_nodes["s$i-0"]="p$i:6379"
        initialize_pod_name_to_advertise_host_port_map["s$i-0"]="p$i:6379"
        for ((j=1; j<=$3; j++)); do
          initialize_redis_cluster_secondary_nodes["s$i-$j"]="10.0.0.$i:700$j"
          topology+="r$i-$j 10.0.0.$i:700$j@1700$j slave p$i 0 1 1 connected"$'\n'
        done
      done
      network_mode=host_network
      prepare_initialize_nodes() { :; }
      get_joined_primary_id() { echo probe >> "$calls"; echo "$1"; }
      get_cluster_nodes_info() { echo view >> "$calls"; echo "$topology"; }
      When call join_initial_secondary_nodes
      The status should be success
      The output should include "verified in all primaries"
      The value "$(grep -c probe "$calls")" should eq "$2"
      The value "$(grep -c view "$calls")" should eq "$(($2 * ($3 + 1)))"
    End
  End

  It "keeps the bootstrap parsers compatible with mawk 1.3.3"
    bootstrap_parsers() {
      declare -f check_cluster_initialized get_joined_primary_id get_first_shard_component get_all_shards_count initial_secondary_role check_initial_secondary_replication
    }
    When call bootstrap_parsers
    The status should be success
    The output should not include "[:"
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

  Describe "build_rebalance_to_zero_command()"
    Context "when REDIS_DEFAULT_PASSWORD is not set"
      It "builds rebalance to zero command without password"
        node_with_port="172.0.0.1:6379"
        node_cluster_id="node1"

        When call build_rebalance_to_zero_command "$node_with_port" "$node_cluster_id"
        The output should eq "timeout 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes "
        The stderr should include "set current component slot to 0 by rebalance command: timeout 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes"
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
        The output should eq "timeout 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes -a password"
        The stderr should include "set current component slot to 0 by rebalance command: timeout 1800 redis-cli  --cluster rebalance 172.0.0.1:6379 --cluster-weight node1=0 --cluster-yes -a ********"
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
    # The external timeout command cannot invoke the redis-cli shell function
    # mocked below. Forward to it in this shell so both responses are exercised.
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
      The output should include "OK"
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
