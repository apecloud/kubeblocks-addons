# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "Redis 6 startup tests require bash 4 or higher."
  exit 0
fi

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis 6 cluster replica startup"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster6-server-start.sh

  setup() {
    ut_mode=true
    retry_times=1
    calls=$(mktemp)
    CURRENT_SHARD_POD_NAME_LIST=r-a-0,r-a-1
    CURRENT_SHARD_POD_FQDN_LIST=r-a-0.r-a-headless,r-a-1.r-a-headless
    CURRENT_POD_NAME=r-a-1
    redis_announce_host_value=10.0.0.3
    redis_announce_port_value=""
    service_port=6379
    neighbor=10.0.0.31:6379@16379
    stale_ids=""
    CURRENT_SHARD_COMPONENT_NAME=r-a
    CLUSTER_NAMESPACE=demo
    ALL_SHARDS_COMPONENT_SHORT_NAMES=a:a,c:c
    rebuild=true
    persistent=false
  }
  Before "setup"
  cleanup() { rm -f "$calls"; }
  After "cleanup"
  cleanup_library() { rm -f "$common_library_file"; }
  AfterAll "cleanup_library"

  check_redis_server_ready_with_retry() { :; }
  remove_rebuild_instance_flag() { :; }
  shutdown_redis_server() { echo shutdown >> "$calls"; }
  forget_cluster_node() { echo "forget $2" >> "$calls"; }
  secondary_replicated_to_primary() { echo "join $1 $2 $3" >> "$calls"; }
  is_rebuild_instance() { "$rebuild"; }
  get_cluster_info() { echo "cluster_state:fail"; }
  check_and_meet_current_primary_node() { :; }
  send_cluster_meet_with_retry() { echo "meet $1:$2 $3:$4" >> "$calls"; }
  getent() {
    case "$2" in
      r-a-0.*) echo "10.0.0.11 $2" ;;
      r-a-1.*) echo "$redis_announce_host_value $2" ;;
    esac
  }

  get_cluster_nodes_info() {
    echo "other $neighbor master - 0 1 1 connected 8192-16383"
    echo "primary 10.0.0.11:$service_port@16379 myself,master - 0 1 1 connected 0-8191"
    echo "replica 10.0.0.32:6379@16379 slave other 0 1 1 connected"
    echo "failed 10.0.0.12:6379@16379 slave,fail primary 0 1 1 disconnected"
    local id
    for id in $stale_ids; do
      if $persistent || ! grep -qx "forget $id" "$calls"; then
        echo "$id $redis_announce_host_value:$service_port@16379 slave,fail primary 0 1 1 disconnected"
      fi
    done
    if grep -q '^join ' "$calls"; then
      echo "new $redis_announce_host_value:$service_port@16379 slave primary 0 1 1 connected"
    fi
  }

  run_start() {
    local status=0
    (scale_redis_cluster_replica) >/dev/null 2>&1 || status=$?
    cat "$calls"
    return "$status"
  }

  It "rebuilds .3 without forgetting nodes at other addresses"
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.3:6379 10.0.0.11:6379 primary"
  End

  It "does not mistake the primary at .11 for itself at .1"
    redis_announce_host_value=10.0.0.1
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.1:6379 10.0.0.11:6379 primary"
  End

  It "joins the primary on 7001 and keeps the node on 7002 on the same host"
    service_port=7001
    redis_announce_port_value=7001
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=a:7001,c:7002
    neighbor=10.0.0.3:7002@17002
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.3:7001 10.0.0.11:7001 primary"
  End

  Context "same-address rebuild"
    Parameters
      "old1"
      "old1 old2"
    End

    It "forgets each stale ID ($1) before joining"
      redis_announce_host_value=10.0.0.9
      stale_ids=$1
      expected=$(for id in $stale_ids; do echo "forget $id"; done)
      When call run_start
      The status should be success
      The output should equal "$expected
join 10.0.0.9:6379 10.0.0.11:6379 primary"
    End
  End

  It "does not match 1.2.3.4 inside 11.2.3.4"
    redis_announce_host_value=1.2.3.4
    neighbor=11.2.3.4:6379@16379
    When call run_start
    The status should be success
    The output should equal "join 1.2.3.4:6379 10.0.0.11:6379 primary"
  End

  It "adds a new replica at .3 when .31 belongs to another shard"
    rebuild=false
    When call run_start
    The status should be success
    The output should equal "join 10.0.0.3:6379 10.0.0.11:6379 primary"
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
End
