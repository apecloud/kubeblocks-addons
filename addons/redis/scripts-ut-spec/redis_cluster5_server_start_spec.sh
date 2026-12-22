# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster5_server_start_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis 5 Cluster Server Start Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster5-server-start.sh

  init() {
    ut_mode=true
    calls=$(mktemp)
    CURRENT_POD_NAME=a-1
    CURRENT_SHARD_POD_NAME_LIST=a-0,a-1
    CURRENT_SHARD_POD_FQDN_LIST=a-0.a.svc.cluster.local,a-1.a.svc.cluster.local
    ALL_SHARDS_COMPONENT_SHORT_NAMES=a,b
    export ALL_SHARDS_POD_FQDN_LIST_A="$CURRENT_SHARD_POD_FQDN_LIST"
    export ALL_SHARDS_POD_FQDN_LIST_B=b-0.b.svc.cluster.local,b-1.b.svc.cluster.local
    CURRENT_SHARD_ADVERTISED_PORT=""
    redis_announce_host_value=10.0.0.13
    redis_announce_port_value=""
    REDIS_DEFAULT_PASSWORD=""
    rebuild=true
    nodes="a0 10.0.0.11:6379@16379 myself,master - 0 0 1 connected 0-8191
b0 10.0.0.31:6379@16379 master - 0 0 2 connected 8192-16383
b1 10.0.0.32:6379@16379 slave b0 0 0 2 connected"
  }
  Before 'init'

  cleanup() { rm -f "$calls"; }
  After 'cleanup'
  cleanup_library() { rm -f "$common_library_file"; }
  AfterAll 'cleanup_library'

  getent() {
    case "$2" in
      a-0.a.svc."${domain:-cluster.local}") echo 10.0.0.11 ;;
      a-1.a.svc."${domain:-cluster.local}") echo "$redis_announce_host_value" ;;
      b-0.b.svc.cluster.local) echo 10.0.0.31 ;;
      b-1.b.svc.cluster.local) echo 10.0.0.32 ;;
      *) return 2 ;;
    esac
  }
  get_cluster_nodes_info() { echo "$nodes"; }

  Describe 'get_current_comp_nodes_for_scale_out_replica'
    It '1. classifies both shard primaries by Pod IP'
      When call get_current_comp_nodes_for_scale_out_replica a-0 6379
      The status should be success
      The output should include 'current_comp_primary_node: 10.0.0.11#10.0.0.11:6379@16379'
      The output should include 'other_comp_primary_nodes: 10.0.0.31#10.0.0.31:6379@16379'
    End

    It '2. classifies the primary by its LoadBalancer host'
      CURRENT_SHARD_ADVERTISED_PORT=lb-0:6379,lb-1:6379
      CURRENT_SHARD_LB_ADVERTISED_HOST=lb-0:10.1.0.11,lb-1:10.1.0.12
      nodes=${nodes/10.0.0.11/10.1.0.11}
      When call get_current_comp_nodes_for_scale_out_replica a-0 6379
      The status should be success
      The output should include 'current_comp_primary_node: 10.1.0.11#10.1.0.11:6379@16379'
    End

    It '2. rejects a missing LoadBalancer host'
      CURRENT_SHARD_ADVERTISED_PORT=lb-0:6379,lb-1:6379
      CURRENT_SHARD_LB_ADVERTISED_HOST=lb-0:10.1.0.11
      When call get_current_comp_nodes_for_scale_out_replica a-0 6379
      The status should equal 1
      The output should include 'Failed to extract lb host'
    End

    It '10. resolves the injected custom cluster domain'
      domain=example.test
      CURRENT_SHARD_POD_FQDN_LIST=${CURRENT_SHARD_POD_FQDN_LIST//cluster.local/$domain}
      When call get_current_comp_nodes_for_scale_out_replica a-0 6379
      The status should be success
      The output should include 'current_comp_primary_node: 10.0.0.11#10.0.0.11:6379@16379'
    End
  End

  Describe 'scale_redis_cluster_replica'
    # Isolate the join path from discovery so a missing primary cannot hide unsafe forget calls.
    get_current_comp_nodes_for_scale_out_replica() {
      current_comp_primary_node=('10.0.0.11#10.0.0.11:6379@16379')
      other_comp_primary_nodes=('10.0.0.31#10.0.0.31:6379@16379')
    }
    check_redis_server_ready_with_retry() { return 0; }
    is_rebuild_instance() { "$rebuild"; }
    remove_rebuild_instance_flag() { :; }
    shutdown_redis_server() { echo shutdown >> "$calls"; }
    check_node_in_cluster_with_retry() { check_node_in_cluster "$@"; }
    get_cluster_announce_ip_with_retry() { echo "$1"; }
    send_cluster_meet_with_retry() { echo "meet $3" >> "$calls"; }
    check_and_meet_other_primary_nodes() { echo primary >> "$calls"; }
    timeout() { shift; "$@"; }

    # The add-node command runs in a subshell. Keep its order relative to forget and meet.
    redis-cli() {
      case "$*" in
        *"--cluster add-node "*)
          echo "add $3 $4" >> "$calls"
          if [ "$nonempty" = true ]; then
            echo "Node is not empty ($REDIS_DEFAULT_PASSWORD)" >&2
            return 1
          fi ;;
        *"--cluster call "*)
          echo "forget all ${!#}" >> "$calls" ;;
        *"cluster forget "*)
          local target="$2:$4"
          shift 4
          if [ -n "$REDIS_DEFAULT_PASSWORD" ]; then
            if [ "$1" != -a ] || [ "$2" != "$REDIS_DEFAULT_PASSWORD" ]; then
              echo 'invalid auth arguments' >> "$calls"
            fi
            shift 2
          fi
          echo "forget $target $3" >> "$calls" ;;
        *) echo unexpected >> "$calls"; return 1 ;;
      esac
    }

    It '3. joins .3 without forgetting either .31 or .32'
      redis_announce_host_value=10.0.0.3
      When run scale_redis_cluster_replica
      The status should be success
      The output should include 'All primary nodes have been successfully met'
      The contents of file "$calls" should not include 'forget'
      The contents of file "$calls" should include 'add 10.0.0.3:6379 10.0.0.11:6379'
      The contents of file "$calls" should include 'meet 10.0.0.31'
    End

    It '4. joins .1 as a replica of .11'
      redis_announce_host_value=10.0.0.1
      When run scale_redis_cluster_replica
      The status should be success
      The output should not include 'is primary node'
      The contents of file "$calls" should include 'add 10.0.0.1:6379 10.0.0.11:6379'
    End

    Context 'with exactly the other Pods healthy'
      Parameters
        'slave,fail' 'a0'
        'master,fail' '-'
        'slave,noaddr' 'a0'
      End

      It "5. forgets a slotless $1 once per healthy node before joining"
        REDIS_DEFAULT_PASSWORD='mock value *'
        nodes="$nodes
old 10.0.0.12:6379@16379 $1 $2 0 0 1 disconnected"
        When run scale_redis_cluster_replica
        The status should be success
        The output should include 'Forgetting obsolete failed node old'
        The contents of file "$calls" should equal "forget 10.0.0.11:6379 old
forget 10.0.0.31:6379 old
forget 10.0.0.32:6379 old
add 10.0.0.13:6379 10.0.0.11:6379
meet 10.0.0.11
meet 10.0.0.31"
      End
    End

    Context 'with a mismatch between healthy nodes and the other Pods'
      Parameters
        'unresolved'
        'suspected'
        'extra'
      End

      It "6. skips forget and joins ($1)"
        nodes="$nodes
old 10.0.0.12:6379@16379 slave,fail a0 0 0 1 disconnected"
        case "$1" in
          unresolved) ALL_SHARDS_POD_FQDN_LIST_B=${ALL_SHARDS_POD_FQDN_LIST_B/b-1/missing} ;;
          suspected) nodes=${nodes/slave b0/slave,fail? b0} ;;
          extra) nodes="$nodes
extra 10.0.0.33:6379@16379 slave b0 0 0 2 connected" ;;
        esac
        When run scale_redis_cluster_replica
        The status should be success
        The output should include 'skip forgetting failed nodes'
        The contents of file "$calls" should not include 'forget'
        The contents of file "$calls" should include 'add 10.0.0.13:6379'
      End
    End

    It '7. preserves suspected failures and failed primaries with slots'
      nodes="$nodes
suspect 10.0.0.12:6379@16379 slave,fail? a0 0 0 1 disconnected
owner 10.0.0.41:6379@16379 master,fail - 0 0 3 disconnected 8192"
      When run scale_redis_cluster_replica
      The status should be success
      The output should include 'All primary nodes have been successfully met'
      The contents of file "$calls" should not include 'forget'
    End

    It '8. never calls cleanup on an ordinary restart'
      rebuild=false
      forget_obsolete_failed_nodes() { echo cleanup >> "$calls"; }
      When run scale_redis_cluster_replica
      The status should be success
      The output should include 'All primary nodes have been successfully met'
      The contents of file "$calls" should not include 'cleanup'
    End

    It '9. does not forget a failed slot owner whose address was reused'
      nodes="$nodes
owner 10.0.0.13:6379@16379 master,fail - 0 0 3 disconnected 8192"
      When run scale_redis_cluster_replica
      The status should be success
      The output should include 'All primary nodes have been successfully met'
      The contents of file "$calls" should not include 'forget'
      The contents of file "$calls" should include 'add 10.0.0.13:6379'
    End

    It '11. handles a nonempty node error on stderr without exposing credentials'
      rebuild=false
      nonempty=true
      REDIS_DEFAULT_PASSWORD=mock_credential
      When run scale_redis_cluster_replica
      The status should be success
      The output should include 'Replica is not empty'
      The output should not include "$REDIS_DEFAULT_PASSWORD"
      The error should not include "$REDIS_DEFAULT_PASSWORD"
      The contents of file "$calls" should not include 'shutdown'
      The contents of file "$calls" should include 'meet 10.0.0.11'
    End
  End
End
