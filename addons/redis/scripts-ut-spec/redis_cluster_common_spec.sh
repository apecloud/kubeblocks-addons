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
      The stderr should include "Failed to execute the check ready command"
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

  Describe "redis_config_get()"
    Context "TLS"
      Parameters
        authenticated "test-password" "-a test-password "
        passwordless "" ""
      End
      It "requests the announce IP over TLS ($1)"
        REDIS_CLI_TLS_CMD="--tls --insecure"
        expected="--tls --insecure -h r-2pk-1.svc -p 6380 ${3}config get cluster-announce-ip"
        redis-cli() {
          [[ "$*" == "$expected" ]] || return 2
          printf 'cluster-announce-ip\n10.0.0.2\n'
        }
        When call redis_config_get r-2pk-1.svc 6380 "$2" "config get cluster-announce-ip"
        The status should eq 0
        The output should eq $'cluster-announce-ip\n10.0.0.2'
      End
    End

    It "discards the reply if redis-cli failed"
      redis-cli() { printf 'cluster-announce-ip\n10.0.0.2\n'; return 42; }
      When call redis_config_get r-2pk-1.svc 6380 "" "config get cluster-announce-ip"
      The status should eq 1
      The stdout should be blank
      The stderr should include "status 42"
    End

    It "rejects a successful command with empty output"
      redis-cli() { return 0; }
      When call redis_config_get r-2pk-1.svc 6380 "" "config get cluster-announce-ip"
      The status should eq 1
      The stdout should be blank
      The stderr should include "no output"
    End
  End

  Describe "parse_cluster_nodes()"
    It "avoids POSIX character classes unsupported by mawk 1.3.3"
      When call declare -f parse_cluster_nodes
      The status should be success
      The output should not include '[[:'
    End

    Parameters
      0 0 ''
      1 0 '[110-<-abcdef0123456789ABCDEF0123456789abcdef01]'
      0 1 '[102->-abcdef0123456789ABCDEF0123456789abcdef01]'
    End
    It "parses mixed-case hex IDs with imp=$1 mig=$2"
      node_id=0123456789ABCDEF0123456789abcdef01234567
      parse_self() {
        parse_cluster_nodes self <<< "$node_id 10.0.0.1:6379@16379 myself,master - 0 0 8 connected 0-99 102 $1"
      }
      When call parse_self "$3"
      The status should be success
      The output should eq "$node_id master - 101 $1 $2 10.0.0.1:6379@16379"
    End
  End

  Describe "probe_cluster_node()"
    setup_probe() {
      node_id=0123456789abcdef0123456789abcdef01234567
      other_id=abcdeabcdeabcdeabcdeabcdeabcdeabcdeabcde
      info_reply=$'cluster_state:ok\r\ncluster_known_nodes:6\r\ncluster_slots_assigned:16384\r\ncluster_size:3\r\ncluster_current_epoch:8\r\n'
      nodes_reply="$node_id 10.0.0.1:6379@16379 myself,master - 0 0 8 connected 0-99 102 105-107"
      info_rc=0 nodes_rc=0
      timeout() {
        [[ $1 == 5 && $2 == redis-cli ]] || return 1
        shift
        "$@"
      }
      redis-cli() {
        case "$*" in
          *"cluster info") printf '%s' "$info_reply"; return "$info_rc" ;;
          *"cluster nodes") printf '%s\n' "$nodes_reply"; return "$nodes_rc" ;;
          *) return 2 ;;
        esac
      }
    }
    Before 'setup_probe'

    It "counts ranges and singletons in Redis 5/6 and identifies importing and migrating slots"
      nodes_reply+=" [110-<-$other_id] [102->-$other_id]"$'\r'
      When call probe_cluster_node redis-0 6379
      The output should eq "state=ok known=6 assigned=16384 size=3 cepoch=8 id=$node_id role=master master=- slots=104 imp=1 mig=1"
      The status should be success
    End

    It "reads the fourth column of a Redis 7 replica even with a hostname and a password warning"
      REDIS_DEFAULT_PASSWORD=secret REDIS_CLI_TLS_CMD="--tls --insecure"
      nodes_reply="$other_id 10.0.0.1:6379@16379,redis-1 slave,myself $node_id 0 0 8 connected"
      timeout() {
        [[ "$*" == *"--tls --insecure"* && "$*" == *"-a secret"* ]] || return 1
        echo "Warning: Using a password" >&2
        shift
        "$@"
      }
      When call probe_cluster_node redis-1 6379
      The output should eq "state=ok known=6 assigned=16384 size=3 cepoch=8 id=$other_id role=slave master=$node_id slots=0 imp=0 mig=0"
      The stderr should include "Warning"
      The status should be success
    End

    Context "redis-cli failure"
      Parameters
        info_rc 42
        nodes_rc 124
        info_reply ''
        info_reply 'NOAUTH Authentication required.'
        nodes_reply '(error) LOADING Redis is loading the dataset in memory'
        nodes_reply 'ERR unknown command'
        nodes_reply ''
      End
      It "discards an unusable $1 ($2)"
        printf -v "$1" '%s' "$2"
        When call probe_cluster_node redis-0 6379
        The status should eq 1
        The stdout should be blank
      End
    End

    Context "invalid INFO fields"
      Parameters
        'cluster_state:ok' 'cluster_state:'
        'cluster_state:ok' 'cluster_state:maybe'
        'cluster_known_nodes:6' 'cluster_known_nodes:0'
        'cluster_slots_assigned:16384' 'cluster_slots_assigned:-1'
        'cluster_size:3' 'cluster_size:2x'
        'cluster_current_epoch:8' ''
      End
      It "rejects a missing or malformed $1"
        info_reply="${info_reply/$1/$2}"
        When call probe_cluster_node redis-0 6379
        The status should eq 1
        The output should be blank
      End
    End

    Context "invalid NODES fields"
      Parameters
        missing
        duplicate
        short
        nonhex
        wrong_flags
        reversed
      End
      It "rejects $1 myself rows or fields"
        case $1 in
          missing) nodes_reply="${nodes_reply/myself/notmyself}" ;;
          duplicate) nodes_reply+=$'\n'"$nodes_reply" ;;
          short) nodes_reply="${nodes_reply:1}" ;;
          nonhex) nodes_reply="z${nodes_reply:1}" ;;
          wrong_flags) nodes_reply="${nodes_reply/master/notmaster}" ;;
          reversed) nodes_reply+=" 20-10" ;;
        esac
        When call probe_cluster_node redis-0 6379
        The status should eq 1
        The output should be blank
      End
    End
  End

  Describe "classify_node_view()"
    Parameters
      fail 1 0 0 0 fresh
      fail 1 0 0 1 dirty
      fail 1 8172 1 2 dirty
      ok 1 16384 1 3 dirty
      ok 3 16384 2 5 forming
      ok 6 16383 3 5 forming
      fail 2 0 0 0 forming
      ok 6 16384 3 5 healthy
    End
    It "classifies $1 known=$2 assigned=$3 size=$4 epoch=$5 as $6"
      When call classify_node_view "state=$1 known=$2 assigned=$3 size=$4 cepoch=$5 id=0123456789abcdef0123456789abcdef01234567 role=master master=- slots=0 imp=0 mig=0"
      The output should eq "$6"
      The status should be success
    End
  End

  Describe "ordered shard discovery"
    clear_shard_fqdns() {
      unset ALL_SHARDS_POD_FQDN_LIST_SH_AA
    }
    Before 'clear_shard_fqdns'
    After 'clear_shard_fqdns'

    It "sorts three shard names in C order and removes duplicates"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="tln:tln,fhd:fhd,9dz:9dz,tln:tln"
      When call list_sorted_shards
      The output should eq $'9dz\nfhd\ntln'
    End

    It "elects the first of five shards"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="tln:tln,9dz:9dz,fhd:fhd,xq9:xq9,2pk:2pk"
      When call get_bootstrap_leader_shard
      The output should eq "2pk"
    End

    It "keeps hostNetwork port lookups exact even for suffixes shared between shards"
      CLUSTER_NAME=r
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a:1000,shard-a:1001"
      When call get_post_provision_service_port r-shard-a-0
      The output should eq "1001"
    End

    It "matches exact cluster and shard names, sorts ordinals numerically and uses the shard's own port"
      CLUSTER_NAME=app-redis
      export ALL_SHARDS_POD_FQDN_LIST_SH_AA="app-redis-sh-aa-10.svc,other-sh-aa-1.svc,app-redis-sh-aa-2.svc,app-redis-sh-a-0.svc,app-redis-sh-aa-xyz.svc"
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="sh-a:1101,sh-aa:1102"
      When call list_shard_endpoints sh-aa
      The output should eq $'app-redis-sh-aa-2 app-redis-sh-aa-2.svc 1102\napp-redis-sh-aa-10 app-redis-sh-aa-10.svc 1102'
    End
  End

  Describe "slot thresholds"
    Parameters
      3 "5461 111 5350"
      4 "4096 83 4013"
      5 "3276 67 3209"
    End
    It "computes T, tolerance and L for $1 shards"
      When call slot_target_and_tol "$1"
      The output should eq "$2"
    End
  End

  Describe "donor selection"
    setup_table() {
      self_id=0000000000000000000000000000000000000001
      donor_id=0000000000000000000000000000000000000002
      timeout() { shift; "$@"; }
      redis-cli() {
        echo "$self_id 10.0.0.1:6379@16379 myself,master - 0 0 1 connected 0-5999"
        echo "$donor_id 10.0.0.2:6379@16379 master - 0 0 1 connected 6000-9499 9501"
        echo "0000000000000000000000000000000000000003 host master,fail - 0 0 1 disconnected 1-6500"
        echo "0000000000000000000000000000000000000004 host slave $self_id 0 0 1 connected"
        echo "0000000000000000000000000000000000000005 host master - 0 0 1 connected 9502-14000 [9502->-$self_id]"
        echo "0000000000000000000000000000000000000006 host master - 0 0 1 connected 0-3275"
      }
    }
    Before 'setup_table'

    It "skips self, failed, replica and open masters and counts the greatest usable surplus"
      When call pick_reshard_donor redis-0 6379 3276 "$self_id"
      The output should eq "$donor_id 225"
      The status should be success
    End

    It "waits when remaining candidates are at or below target"
      When call pick_reshard_donor redis-0 6379 3501 "$self_id"
      The output should be blank
      The status should eq 1
    End
  End

  Describe "switchover safety"
    Parameters
      redis-cluster-switchover.sh
      redis-cluster6-switchover.sh
    End
    It "$1 still rejects an open slot through check_slots_covered"
      check_switchover() {
        local __SOURCED__=1
        # shellcheck disable=SC1090
        source "../redis-cluster-scripts/$1"
        ut_mode=true service_port=6379
        getent() { echo "10.0.0.2"; }
        check_redis_role() { echo secondary; }
        get_current_shard_primary() { echo primary:6379; }
        redis-cli() {
          [[ "$*" == "--cluster check primary:6379 -p 6379" ]] || return 2
          echo "[OK] All 16384 slots covered."
          echo "[WARNING] The following slots are open: 1"
        }
        do_switchover candidate candidate.svc true
      }
      When call check_switchover "$1"
      The status should eq 1
      The stderr should include "slots are covered but cluster check is not stable"
      The stderr should include "Cluster health check failed"
    End
  End

  Describe "cluster_check_stable()"
    Parameters
      stable 0 0
      incomplete 0 1
      "[ERR] check failed" 0 1
      "[WARNING] The following slots are open: 1" 0 1
      "Node has slots in importing state" 0 1
      "Node has slots in migrating state" 0 1
      stable 124 1
    End
    It "checks full coverage, timeout and warnings ($1, rc=$2)"
      warning="$1" check_rc="$2"
      timeout() {
        [[ "$*" == "5 redis-cli --cluster check redis-0:6379"* ]] || return 2
        if [[ "$warning" != incomplete ]]; then echo "[OK] All 16384 slots covered."; fi
        echo "$warning" >&2
        return "$check_rc"
      }
      When call cluster_check_stable redis-0 6379
      The status should eq "$3"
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

  Describe "postProvision write commands"
    It "keeps the password out of xtrace and returns failure before restoring tracing"
      run_writes() (
        ut_mode=false
        REDIS_DEFAULT_PASSWORD=redis
        timeout() { return 42; }
        set -x
        create_redis_cluster "a:6379 b:6379 c:6379" && return 2
        scale_out_shard_primary_join_cluster "d:6379" "a:6379" && return 2
        secondary_replicated_to_primary "r:6379" "a:6379" id && return 2
        scale_out_shard_reshard "a:6379" target 100 source && return 2
        [[ $- == *x* ]]
      )
      When run run_writes
      The status should eq 0
      The stderr should include "********"
      The stderr should not include "-a redis"
      The stderr should include "Failed to reshard"
    End
  End

  Describe "build_reshard_command()"
    It "passes a specific donor through the command runner with TLS and the data timeout"
      REDIS_CLI_TLS_CMD="--tls --insecure"
      timeout() { echo "$*"; }
      When call scale_out_shard_reshard node:6379 recipient 1024 donor
      The output should eq "1800 redis-cli --tls --insecure --cluster reshard node:6379 --cluster-from donor --cluster-to recipient --cluster-slots 1024 --cluster-yes"
      The stderr should include "--cluster-from donor"
      The status should be success
    End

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