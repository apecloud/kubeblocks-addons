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

  Describe "redis-cli exit status"
    It "rejects PONG when redis-cli fails"
      redis-cli() { echo "PONG"; return 42; }

      When call check_redis_server_ready "redis-0" "6379"
      The status should eq 1
      The stderr should include "Redis PING failed for redis-0:6379 (exit status 42)"
    End

    It "discards cluster info when redis-cli fails"
      redis-cli() { echo "cluster_state:ok"; return 42; }

      When call get_cluster_info "redis-0" "6379"
      The status should eq 1
      The stdout should be blank
      The stderr should include "Failed to execute the get cluster info command"
    End

    It "discards cluster nodes when redis-cli fails"
      redis-cli() { echo "node1 10.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5460"; return 42; }

      When call get_cluster_nodes_info "redis-0" "6379"
      The status should eq 1
      The stdout should be blank
      The stderr should include "Failed to execute the get cluster nodes info command"
    End
  End

  Describe "password masking in command logs"
    setup_logging() {
      REDIS_DEFAULT_PASSWORD='p[a]ss*?w'
      SERVICE_PORT=6379
    }
    Before "setup_logging"

    with_trace() {
      local trace="$1" rc=0
      shift
      if [[ "$trace" == on ]]; then
        ut_mode=false
        set -x
      fi
      "$@" || rc=$?
      set +x
      return "$rc"
    }

    Context "when PING fails"
      redis-cli() { echo "$ping_reply"; return "$ping_rc"; }
      Parameters
        off 42 PONG
        off 0 LOADING
        on 42 PONG
        on 0 LOADING
      End

      It "reports only the endpoint and exit status for $3 with tracing $1"
        ping_rc="$2" ping_reply="$3"
        When run with_trace "$1" check_redis_server_ready redis-0 6379
        The status should eq 1
        The stdout should be blank
        The stderr should include "redis-0:6379 (exit status $2)"
        The stderr should not include "redis-cli"
        The stderr should not include "$ping_reply"
        The stderr should not include "$REDIS_DEFAULT_PASSWORD"
      End
    End

    # Exercise the callers too. Builders return an authenticated command on
    # stdout for execution, which must stay out of the caller's trace.
    timeout() { shift; "$@"; }
    redis-cli() {
      [[ " $* " == *" -a $REDIS_DEFAULT_PASSWORD "* ]] || return 1
      return "${cli_rc:-0}"
    }

    Context "when the password matches part of the command"
      capture_command_log() { "$@" 2>&1; }

      Parameters:dynamic
        for password in redis cluster; do
          %data "$password" "cluster meet" send_cluster_meet host 6379 10.0.0.2 6379 16379
          %data "$password" "--cluster fix" fix_cluster_slots host:6379 6379
          %data "$password" "--cluster rebalance" scale_in_shard_rebalance_to_zero host:6379 oldid
          %data "$password" "--cluster del-node" scale_in_shard_del_node host:6379 oldid
          %data "$password" "acl save" execute_acl_save 6379
          %data "$password" "--cluster call host:6379 cluster forget" forget_cluster_node host:6379 oldid
        done
      End

      It "preserves the command and masks only the authentication argument in $3 with $1"
        REDIS_DEFAULT_PASSWORD="$1"
        When run capture_command_log "${@:3}"
        The status should eq 0
        The stdout should include "redis-cli "
        The stdout should include " $2"
        The stdout should include "-a ********"
        The stdout should not include "-a $1"
        The stderr should be blank
      End
    End

    Context "commands logged to stdout"
      Parameters
        send_cluster_meet redis-0 6379 10.0.0.2 6379 16379
        forget_cluster_node redis-0:6379 oldid
      End

      It "masks the password in $1 even with tracing enabled"
        When run with_trace on "$@"
        The status should eq 0
        The stdout should include "-a ********"
        The stdout should not include "$REDIS_DEFAULT_PASSWORD"
        The stderr should not include "$REDIS_DEFAULT_PASSWORD"
      End
    End

    Context "commands logged to stderr"
      Parameters
        fix_cluster_slots redis-0:6379 6379
        scale_in_shard_rebalance_to_zero redis-0:6379 oldid
        scale_in_shard_del_node redis-0:6379 oldid
        secondary_member_leave_del_node redis-0:6379 oldid true
        execute_acl_save 6379
      End

      It "masks the password through command construction and execution in $1"
        When run with_trace on "$@"
        The status should eq 0
        The stdout should be blank
        The stderr should include "-a ********"
        The stderr should not include "$REDIS_DEFAULT_PASSWORD"
      End

      It "still returns failure when redis-cli fails in $1"
        cli_rc=42
        When run with_trace on "$@"
        The status should eq 1
        The stdout should be blank
        The stderr should include "Failed to"
        The stderr should not include "$REDIS_DEFAULT_PASSWORD"
      End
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

  Describe "count_node_slots()"
    get_cluster_nodes_info() { echo "id 10.0.0.1:31000@41000 myself,master - 0 0 1 connected $slot_list"; }
    Parameters
      0 "0-4 6 [7-<-deadbeef]" "6"
      1 "invalid" ""
      1 "4-1" ""
      1 "16384" ""
    End

    It "validates the slot list '$2' before treating a primary as empty"
      slot_list="$2"
      When call count_node_slots host 6379 id
      The status should eq "$1"
      The stdout should eq "$3"
    End
  End

  Describe "get_first_shard_component()"
    It "orders short names by byte, with digits before letters"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-f:shard-f,shard-t:shard-t,shard-9:shard-9"
      When call get_first_shard_component
      The status should eq 0
      The output should eq "shard-9"
    End

    It "rejects a missing shard list"
      ALL_SHARDS_COMPONENT_SHORT_NAMES=""
      When call get_first_shard_component
      The status should eq 1
      The stderr should include "ALL_SHARDS_COMPONENT_SHORT_NAMES"
    End
  End

  Describe "check_cluster_initialized()"
    get_cluster_info_with_retry() {
      local state=fail known=1 slots=0 size=0 epoch=0
      case "$1" in
        healthy) state=ok; known=6; slots=16384; size=3; epoch=3 ;;
        unreachable) return 1 ;;
        joined) known=3 ;;
        partial) slots=8172 ;;
        dirty) epoch=2 ;;
        bad) known=unknown ;;
        missing) echo "cluster_state:ok"; return 0 ;;
        empty) return 0 ;;
        invalid) state=unknown ;;
        too-small) state=ok; known=2; slots=16384; size=2 ;;
        crlf) printf 'cluster_state:ok\r\ncluster_known_nodes:6\r\ncluster_slots_assigned:16384\r\ncluster_size:3\r\ncluster_current_epoch:4\r\n'; return 0 ;;
      esac
      printf '%s\n' "cluster_state:$state" "cluster_known_nodes:$known" "cluster_slots_assigned:$slots" \
        "cluster_size:$size" "cluster_current_epoch:$epoch"
    }

    Parameters
      0 "healthy"
      0 "unreachable,healthy"
      0 "crlf"
      1 "new1,new2"
      2 "new1,unreachable"
      2 "joined,new2"
      2 "partial"
      2 "dirty"
      2 "new1,missing"
      2 "bad"
      2 "invalid"
      2 "too-small"
      2 "empty"
      2 ""
      2 ",,"
    End

    It "classifies '$2' with status $1"
      When call check_cluster_initialized "$2"
      The status should eq "$1"
      The stderr should not include "syntax error"
      The stdout should not include "not initialized"
    End
  End

  Describe "check_initialize_nodes_empty()"
    redis-cli() {
      echo "Warning: using a password" >&2
      case "$*" in
        *"full"*) echo 1 ;;
        *"error"*) echo 0; return 1 ;;
        *"invalid"*) echo ERR ;;
        *"empty"*) printf '0\r\n' ;;
        *) return 1 ;;
      esac
    }

    Context "with two candidates"
      Parameters
        "empty" 0
        "full" 1
        "error" 1
        "invalid" 1
      End

      It "validates DBSIZE on every candidate including $1"
        REDIS_DEFAULT_PASSWORD=fixture
        When call check_initialize_nodes_empty empty:6379 "$1:6380"
        The status should eq "$2"
        The stderr should include "Warning: using a password"
      End
    End

    It "rejects an empty candidate set"
      When call check_initialize_nodes_empty
      The status should eq 1
    End
  End

  It "rejects an empty node ID even if CLUSTER NODES has blank lines"
    get_cluster_nodes_info() { printf '\nnode1 10.1.1.1:6379@16379 myself,master - 0 0 1 connected\n'; }
    When call count_node_slots host 6379 ""
    The status should eq 1
    The stdout should be blank
  End

  It "keeps credentials off the trace through DBSIZE, create and add-node"
    timeout() { return 0; }
    redis-cli() { echo 0; }
    trace_initialization() {
      ut_mode=false
      REDIS_DEFAULT_PASSWORD=trace_fixture
      set -x
      check_initialize_nodes_empty one:6379 || return 1
      create_redis_cluster "one:6379 two:6379 three:6379" || return 1
      secondary_replicated_to_primary replica:6379 one:6379 id || return 1
      set +x
    }
    When run trace_initialization
    The status should eq 0
    The stderr should include "initialize cluster command"
    The stderr should not include "trace_fixture"
    The stdout should not include "trace_fixture"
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

  Describe "copy_redis_cluster_acl()"
    setup_acl() {
      CURRENT_SHARD_POD_FQDN_LIST="new-0.ns,new-1.ns"
      KB_CLUSTER_POD_FQDN_LIST="new-0.ns,new-1.ns,source"
      SERVICE_PORT=6379
      REDIS_DEFAULT_PASSWORD=""
      REDIS_CLI_TLS_CMD=""
      reply_mode=ok
    }
    Before "setup_acl"

    get_cluster_info_with_retry() {
      case "$1" in
        new-0.ns|new-1.ns) echo "probed own pod" >&2 ;;
        offline) return 1 ;;
        no-state) echo "cluster_state:"; return 0 ;;
        failed) echo "cluster_state:fail"; return 0 ;;
      esac
      printf 'cluster_state:ok\r\n'
    }

    redis-cli() {
      local host port
      if [[ -n "$REDIS_DEFAULT_PASSWORD" ]]; then
        [[ "$*" == *"--tls --insecure"* && "$*" == *"-a $REDIS_DEFAULT_PASSWORD"* ]] || return 1
        echo "Warning: using a password" >&2
      fi
      while (( $# )); do
        case "$1" in
          -h) host=$2; shift 2 ;;
          -p) port=$2; shift 2 ;;
          ACL) shift; break ;;
          *) shift ;;
        esac
      done
      echo "$1 $host:$port" >&2
      case "$1" in
        LIST)
          case "$host" in
            empty) return 0 ;;
            mixed) printf 'user bob on\nERR rejected\n'; return 0 ;;
            error) echo "user bob on"; return 1 ;;
            only-default) echo "user default on"; return 0 ;;
          esac
          printf 'user default on\r\nuser bob on #rule_fixture ~* &* +@all\r\n'
          ;;
        SETUSER|SAVE)
          if [[ "$1" == SETUSER && "$*" != 'SETUSER bob on #rule_fixture ~* &* +@all' ]]; then
            echo "unexpected rule" >&2
            return 1
          fi
          case "$reply_mode:$host" in
            "$1-rc:new-1.ns") echo OK; return 1 ;;
            "$1-err:new-1.ns") echo "ERR rejected" ;;
            *) printf 'OK\r\n' ;;
          esac
          ;;
        *) return 1 ;;
      esac
    }

    It "selects an exact non-local source, checks all lines and saves on both pods"
      KB_CLUSTER_POD_FQDN_LIST="$CURRENT_SHARD_POD_FQDN_LIST,offline,no-state,failed,empty,mixed,error,new-0.ns-old"
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=new-0:31001
      shopt -s nullglob
      When call copy_redis_cluster_acl
      The status should eq 0
      The stderr should eq $'LIST empty:6379\nLIST mixed:6379\nLIST error:6379\nLIST new-0.ns-old:31001\nSETUSER new-0.ns:6379\nSAVE new-0.ns:6379\nSETUSER new-1.ns:6379\nSAVE new-1.ns:6379'
    End

    It "accepts a valid default-only list without setting the default user"
      KB_CLUSTER_POD_FQDN_LIST=only-default
      When call copy_redis_cluster_acl
      The status should eq 0
      The stderr should eq $'LIST only-default:6379\nSAVE new-0.ns:6379\nSAVE new-1.ns:6379'
    End

    It "rejects an empty target list before probing sources"
      CURRENT_SHARD_POD_FQDN_LIST=""
      When call copy_redis_cluster_acl
      The status should eq 1
      The stderr should not include "LIST "
    End

    Context "when no valid source is available"
      Parameters
        "empty"
        "mixed"
        "error"
        "no-state"
        "failed"
        "offline"
      End

      It "rejects $1 and makes no writes"
        KB_CLUSTER_POD_FQDN_LIST="$CURRENT_SHARD_POD_FQDN_LIST,$1"
        When call copy_redis_cluster_acl
        The status should eq 1
        The stderr should not include "SETUSER "
        The stderr should not include "SAVE "
        The stderr should not include "probed own pod"
      End
    End

    Context "with TLS and a password under xtrace"
      trace_acl() {
        ut_mode=false
        REDIS_CLI_TLS_CMD="--tls --insecure"
        REDIS_DEFAULT_PASSWORD=auth_fixture
        local result=0
        set -x
        copy_redis_cluster_acl || result=$?
        [[ "$-" == *x* ]] || return 2
        set +x
        return "$result"
      }
      Parameters
        ok 0
        SETUSER-rc 1
        SETUSER-err 1
        SAVE-rc 1
        SAVE-err 1
      End

      It "checks the command and reply for $1 and restores tracing safely"
        reply_mode="$1"
        When run trace_acl
        The status should eq "$2"
        The stderr should include "Warning: using a password"
        The stderr should include "SETUSER new-1.ns:6379"
        The stderr should not include "auth_fixture"
        The stderr should not include "rule_fixture"
        The stdout should be blank
      End
    End
  End

  It "keeps credentials off the trace through primary add-node and reshard"
    timeout() { return 0; }
    trace_scale_out() {
      ut_mode=false
      REDIS_DEFAULT_PASSWORD=trace_fixture
      set -x
      scale_out_shard_primary_join_cluster new:6379 old:6379 || return 1
      scale_out_shard_reshard new:6379 id 4000 || return 1
      set +x
    }
    When run trace_scale_out
    The status should eq 0
    The stderr should include "reshard command"
    The stderr should not include "trace_fixture"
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
