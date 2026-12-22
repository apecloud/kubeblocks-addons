# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster6_server_start_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster 6 Server Start Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster6-server-start.sh

  init() {
    ut_mode="true"
    retry_times=1
    calls=$(mktemp)
  }
  BeforeAll "init"

  cleanup() {
    rm -f "$common_library_file" "$calls"
  }
  AfterAll "cleanup"

  setup() {
    : > "$calls"
    SERVICE_PORT=6379
    CURRENT_POD_NAME=r-a-1
    CURRENT_SHARD_POD_NAME_LIST=r-a-0,r-a-1
    CURRENT_SHARD_POD_FQDN_LIST=r-a-0.r-a-headless,r-a-1.r-a-headless
    CURRENT_SHARD_COMPONENT_NAME=r-a
    CLUSTER_NAMESPACE=demo
    ALL_SHARDS_COMPONENT_SHORT_NAMES=a:a,c:c
    export ALL_SHARDS_POD_FQDN_LIST_A="$CURRENT_SHARD_POD_FQDN_LIST"
    export ALL_SHARDS_POD_FQDN_LIST_C=r-c-0.r-c-headless,r-c-1.r-c-headless
    redis_announce_host_value=10.0.0.3
    redis_announce_port_value=""
    REDIS_DEFAULT_PASSWORD=""
    REDIS_CLI_TLS_CMD=""
    rebuild=true
    c0_addr=10.0.0.31:6379@16379
    c1_ip=10.0.0.32
    c1="idc1 10.0.0.32:6379@16379 slave idc0 0 1 1 connected"
    old_a1="olda1 10.0.0.12:6379@16379 slave,fail ida0 1 1 1 connected"
  }
  Before "setup"

  is_rebuild_instance() { "$rebuild"; }
  remove_rebuild_instance_flag() { :; }
  check_redis_server_ready_with_retry() { return 0; }
  shutdown_redis_server() { echo shutdown >> "$calls"; }
  timeout() { shift; "$@"; }
  getent() {
    case "$2" in
      r-a-0*) echo "10.0.0.11 x" ;;
      r-a-1*) echo "$redis_announce_host_value x" ;;
      r-c-0*) echo "${c0_addr%%:*} x" ;;
      r-c-1*) [ -n "$c1_ip" ] && echo "$c1_ip x" ;;
    esac
  }

  # Put the other primary first to catch a wrong shard assignment on a shared host.
  get_cluster_nodes_info() {
    echo "idc0 $c0_addr master - 0 1 1 connected 8192-16383"
    echo "ida0 10.0.0.11:6379@16379 myself,master - 0 1 1 connected 0-8191"
    echo "$c1"
    if [ -n "$old_a1" ] && ! grep -q '^forget olda1' "$calls"; then
      echo "$old_a1"
    fi
    if grep -q '^add-node' "$calls"; then
      echo "new $redis_announce_host_value:6379@16379 slave ida0 0 1 1 connected"
    fi
  }

  # Only the fresh node has not yet joined the healthy cluster.
  get_cluster_info() {
    if [ "$1" = "127.0.0.1" ]; then
      echo "cluster_state:fail"
    else
      echo "cluster_state:ok"
    fi
  }

  redis-cli() {
    if [ -n "$REDIS_CLI_TLS_CMD" ]; then
      if [[ "$1" != --tls || "$2" != --cacert || "$3" != /test/ca.crt || "$8" != -a || "$9" != "$REDIS_DEFAULT_PASSWORD" ]]; then
        echo "invalid TLS or auth arguments" >> "$calls"
        return 1
      fi
      shift 3
      echo "tls $8" >> "$calls"
    fi
    case "$*" in
      *"cluster myid")
        case "$2" in
          r-a-0*) echo ida0 ;;
          r-c-0*) echo idc0 ;;
          r-c-1*) [ -n "$c1_ip" ] || return 1; echo idc1 ;;
        esac ;;
      *"--cluster call "*) echo "forget ${!#} via cluster call" >> "$calls" ;;
      *"cluster forget "*) echo "forget ${!#} $2" >> "$calls" ;;
      *"add-node "*)
        shift
        echo "$*" >> "$calls"
        echo OK ;;
    esac
  }

  # The startup script can exit early. Keep its status and observe commands across subshells.
  run_start() {
    local status=0
    (scale_redis_cluster_replica) >/dev/null 2>&1 || status=$?
    cat "$calls"
    return "$status"
  }

  It "1. forgets only the stale replica on each healthy node before joining"
    When call run_start
    The status should be success
    The output should equal "forget olda1 10.0.0.11
forget olda1 10.0.0.31
forget olda1 10.0.0.32
add-node 10.0.0.3:6379 10.0.0.11:6379 --cluster-slave --cluster-master-id ida0"
  End

  It "2. does not mistake the primary at .11 for itself at .1"
    redis_announce_host_value=10.0.0.1
    When call run_start
    The status should be success
    The output should include "add-node 10.0.0.1:6379 10.0.0.11:6379"
  End

  It "3. removes a failed slotless primary and an addressless replica"
    redis_announce_host_value=10.0.0.14
    old_a1="olda1 10.0.0.12:6379@16379 master,fail - 1 1 1 connected
old2 :0@0 slave,noaddr ida0 1 1 1 disconnected"
    When call run_start
    The status should be success
    The line 1 of output should include "forget olda1 "
    The line 4 of output should include "forget old2 "
    The line 7 of output should include "add-node "
  End

  It "4a. skips cleanup if a failed replica cannot answer cluster myid"
    c1_ip=""
    c1="idc1 10.0.0.32:6379@16379 slave,fail idc0 0 1 1 disconnected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "4b. skips cleanup while another pod is suspected to have failed"
    redis_announce_host_value=10.0.0.14
    c1="idc1 10.0.0.32:6379@16379 slave,fail? idc0 0 1 1 disconnected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "4c. skips cleanup if there are more healthy nodes than other pods"
    redis_announce_host_value=10.0.0.14
    c1="$c1
extra 10.0.0.33:6379@16379 slave idc0 0 1 1 connected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "5. preserves a suspected failure and a failed primary with slots"
    redis_announce_host_value=10.0.0.14
    old_a1="olda1 10.0.0.12:6379@16379 slave,fail? ida0 1 1 1 disconnected
old2 10.0.0.13:6379@16379 master,fail - 1 1 1 disconnected 42"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "6a. compares IDs when a recovered pod reuses the still healthy old address"
    old_a1="olda1 10.0.0.12:6379@16379 slave ida0 1 1 1 connected"
    c1_ip=10.0.0.12
    c1="idc1 10.0.0.32:6379@16379 slave,fail idc0 0 1 1 disconnected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "6b. keeps another failed replica whose address is now ours"
    redis_announce_host_value=10.0.0.32
    c1_ip=""
    c1="idc1 10.0.0.32:6379@16379 slave,fail idc0 0 1 1 disconnected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  It "7. joins on normal startup without calling rebuild cleanup"
    rebuild=false
    forget_obsolete_failed_nodes() { echo "called rebuild cleanup" >> "$calls"; }
    When call run_start
    The status should be success
    The output should not include "called rebuild cleanup"
    The output should include "add-node"
  End

  It "8. adds a new replica at .3 even if .31 already belongs to the cluster"
    rebuild=false
    old_a1=""
    When call run_start
    The status should be success
    The output should include "add-node 10.0.0.3:6379"
  End

  It "9. joins its own primary and keeps the other primary on the same host"
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=a:6379,c:7003
    redis_announce_host_value=10.0.0.31
    redis_announce_port_value=6379
    c0_addr=10.0.0.31:7003@17003
    When call run_start
    The status should be success
    The output should equal "add-node 10.0.0.31:6379 10.0.0.11:6379 --cluster-slave --cluster-master-id ida0"
  End

  It "10. forgets only the exact LB address at .13 and keeps .131"
    CURRENT_SHARD_ADVERTISED_PORT=lb-0:6379,lb-1:6379
    CURRENT_SHARD_LB_ADVERTISED_HOST=lb-0:10.0.0.11,lb-1:10.0.0.13
    redis_announce_host_value=10.0.0.13
    redis_announce_port_value=6379
    c0_addr=10.0.0.131:6379@16379
    old_a1="olda1 10.0.0.13:6379@16379 slave,fail ida0 1 1 1 disconnected"
    When call run_start
    The status should be success
    The output should equal "forget olda1 via cluster call
add-node 10.0.0.13:6379 10.0.0.11:6379 --cluster-slave --cluster-master-id ida0"
  End

  It "11. does not match 1.2.3.4 inside 11.2.3.4"
    redis_announce_host_value=1.2.3.4
    redis_announce_port_value=6379
    c0_addr=11.2.3.4:6379@16379
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End

  check_tls_cleanup() {
    (ut_mode=false; set -x; forget_obsolete_failed_nodes 10.0.0.11 6379; [[ $- == *x* ]]) 2>&1 || return 1
    cat "$calls"
  }

  It "12. passes TLS and authentication to myid and forget without tracing the password"
    REDIS_CLI_TLS_CMD="--tls --cacert /test/ca.crt"
    REDIS_DEFAULT_PASSWORD="unit-test-only"
    When call check_tls_cleanup
    The status should be success
    The output should not include "$REDIS_DEFAULT_PASSWORD"
    The output should not include "invalid TLS or auth arguments"
    The output should include "tls myid"
    The output should include "tls forget"
  End

  It "13. adds a replica at a prefix IP without forgetting another failed replica"
    rebuild=false
    old_a1=""
    c1_ip=""
    c1="idc1 10.0.0.32:6379@16379 slave,fail idc0 0 1 1 disconnected"
    When call run_start
    The status should be success
    The output should not include "forget"
    The output should include "add-node"
  End
End
