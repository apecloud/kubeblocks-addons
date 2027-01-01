# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "Redis 5 startup tests require bash 4 or higher."
  exit 0
fi

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis 5 cluster replica startup"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster5-server-start.sh

  setup() {
    ut_mode=true
    retry_times=1
    calls=$(mktemp)
    CURRENT_SHARD_POD_NAME_LIST=r-a-0,r-a-1
    CURRENT_SHARD_POD_FQDN_LIST=r-a-0.r-a-headless.demo.svc.example.test,r-a-1.r-a-headless.demo.svc.example.test
    CURRENT_POD_NAME=r-a-1
    ALL_SHARDS_COMPONENT_SHORT_NAMES=a:a,c:c
    CURRENT_SHARD_ADVERTISED_PORT=""
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=""
    redis_announce_host_value=10.0.0.3
    redis_announce_port_value=""
    service_port=6379
    neighbor=10.0.0.31:6379@16379
    stale_ids=""
    rebuild=true
    persistent=false
    joined=false
    synced=true
  }
  Before "setup"
  cleanup() { rm -f "$calls"; }
  After "cleanup"
  cleanup_library() { rm -f "$common_library_file"; }
  AfterAll "cleanup_library"

  is_rebuild_instance() { "$rebuild"; }
  remove_rebuild_instance_flag() { rebuild=false; }
  timeout() { shift; "$@"; }
  getent() {
    case "$*" in
      "hosts r-a-0.r-a-headless.demo.svc.example.test") echo "10.0.0.11 $2" ;;
      "hosts r-a-1.r-a-headless.demo.svc.example.test") echo "$redis_announce_host_value $2" ;;
      *) return 2 ;;
    esac
  }

  # Redis commands run in subshells. Replay their effects from the call log.
  nodes_for() {
    local primary_role=myself,master other_role=master id
    if [ "$1" = "${neighbor%@*}" ]; then
      primary_role=master
      other_role=myself,master
    fi
    echo "other $neighbor $other_role - 0 1 1 connected 8192-16383"
    echo "primary 10.0.0.11:$service_port@$((service_port + 10000)) $primary_role - 0 1 1 connected 0-8191"
    echo "replica 10.0.0.32:6379@16379 slave other 0 1 1 connected"
    for id in $stale_ids; do
      if $persistent || ! grep -qx "forget $id" "$calls"; then
        echo "$id $redis_announce_host_value:$service_port@16379 slave,fail primary 0 1 1 disconnected"
      fi
    done
    if [ "$other_role" = master ] || $synced; then
      if $joined || grep -q '^join ' "$calls"; then
        echo "new $redis_announce_host_value:$service_port@$((service_port + 10000)) slave primary 0 1 1 connected"
      fi
    fi
  }

  redis-cli() {
    local host port
    while :; do
      case "$1" in
        -h) host=$2; shift 2 ;;
        -p) port=$2; shift 2 ;;
        -a) shift 2 ;;
        *) break ;;
      esac
    done
    case "$*" in
      ping) echo PONG ;;
      "cluster nodes") nodes_for "$host:$port" ;;
      "--cluster call "*" cluster forget "*) echo "forget $6" >> "$calls" ;;
      "--cluster add-node "*" --cluster-slave --cluster-master-id "*) echo "join $3 $4 $7" >> "$calls" ;;
      "cluster meet "*) echo "meet $host:$port $3:$4@$5" >> "$calls" ;;
      shutdown) echo shutdown >> "$calls" ;;
      *) echo "unexpected $*" >> "$calls"; return 1 ;;
    esac
  }

  run_start() {
    local status=0
    (scale_redis_cluster_replica) >/dev/null 2>&1 || status=$?
    cat "$calls"
    return "$status"
  }

  It "uses the injected DNS domain and keeps .31 and .32 when rebuilding .3"
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.3:6379 10.0.0.11:6379 primary"
  End

  It "does not match 1.2.3.4 inside 11.2.3.4"
    redis_announce_host_value=1.2.3.4
    neighbor=11.2.3.4:6379@16379
    When call run_start
    The status should be success
    The output should equal "join 1.2.3.4:6379 10.0.0.11:6379 primary"
  End

  It "does not mistake the primary at .11 for itself at .1"
    redis_announce_host_value=10.0.0.1
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.1:6379 10.0.0.11:6379 primary"
  End

  Context "HostNetwork with another primary on the same host"
    host_network() {
      service_port=7001
      redis_announce_port_value=7001
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=a:7001,c:7002
      neighbor=10.0.0.3:7002@17002
    }
    Before "host_network"

    It "rebuilds on 7001 without forgetting 7002"
      When call run_start
      The status should be success
      The output should equal "join 10.0.0.3:7001 10.0.0.11:7001 primary"
    End

    It "adds a replica even though 7002 is already present"
      rebuild=false
      When call run_start
      The status should be success
      The output should equal "join 10.0.0.3:7001 10.0.0.11:7001 primary"
    End

    It "meets the other primary when it has not seen 7001 yet"
      synced=false
      When call run_start
      The status should be success
      The output should equal "join 10.0.0.3:7001 10.0.0.11:7001 primary
meet 127.0.0.1:7001 10.0.0.3:7002@17002"
    End
  End

  Context "same-address rebuild"
    Parameters
      "old1"
      "old1 old2"
    End

    It "forgets each stale ID ($1) before joining"
      stale_ids=$1
      expected=$(for id in $stale_ids; do echo "forget $id"; done)
      When call run_start
      The status should be success
      The output should equal "$expected
join 10.0.0.3:6379 10.0.0.11:6379 primary"
    End
  End

  It "shuts down without joining when a stale ID persists"
    stale_ids=old1
    persistent=true
    When call run_start
    The status should be failure
    The output should include "forget old1"
    The output should include "shutdown"
    The output should not include "join"
  End

  It "forgets the old ID at the advertised LoadBalancer address"
    CURRENT_SHARD_ADVERTISED_PORT=r-a-0:31000,r-a-1:31001
    CURRENT_SHARD_LB_ADVERTISED_HOST=r-a-0:10.0.0.11,r-a-1:10.0.0.9
    redis_announce_host_value=10.0.0.9
    redis_announce_port_value=6379
    stale_ids=old1
    When call run_start
    The status should be success
    The output should equal "forget old1
join 10.0.0.9:6379 10.0.0.11:6379 primary"
  End

  It "stops discovery when a LoadBalancer host is missing"
    CURRENT_SHARD_ADVERTISED_PORT=r-a-0:31000,r-a-1:31001
    CURRENT_SHARD_LB_ADVERTISED_HOST=r-a-0:10.0.0.11
    When call get_current_comp_nodes_for_scale_out_replica 10.0.0.11 6379
    The status should be failure
    The output should include "r-a-1"
  End

  It "adds a replica at .3 next to .31"
    rebuild=false
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.3:6379 10.0.0.11:6379 primary"
  End

  It "meets the current primary on a joined replica restart"
    rebuild=false
    joined=true
    When call run_start
    The status should be success
    The output should equal "meet 127.0.0.1:6379 10.0.0.11:6379@16379"
  End

  It "meets the other primary on a primary restart"
    rebuild=false
    CURRENT_POD_NAME=r-a-0
    redis_announce_host_value=10.0.0.11
    When call run_start
    The status should be success
    The output should equal "meet 10.0.0.11:6379 10.0.0.31:6379@16379"
  End
End
