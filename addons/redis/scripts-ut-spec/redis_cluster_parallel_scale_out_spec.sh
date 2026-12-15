# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "Parallel shard scale-out tests require Bash 4 or higher."
  exit 0
fi

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis Cluster parallel scale-out"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  cleanup() { rm -f "$common_library_file"; }
  AfterAll 'cleanup'

  # Two fresh shards sort before the three existing members. Run each
  # postProvision against the same initial view, before either has joined.
  provision_shard() {
    ut_mode=true
    CURRENT_SHARD_COMPONENT_SHORT_NAME="$1"
    CURRENT_SHARD_COMPONENT_NAME="redis-$1"
    CURRENT_SHARD_POD_NAME_LIST="redis-$1-0"
    KB_CLUSTER_COMPONENT_LIST="bbb,ccc,ddd,fff,ggg"
    KB_CLUSTER_POD_NAME_LIST="redis-bbb-0,redis-ccc-0,redis-ddd-0,redis-fff-0,redis-ggg-0"
    KB_CLUSTER_POD_FQDN_LIST="$KB_CLUSTER_POD_NAME_LIST"
    SERVICE_PORT=6379
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="redis-ddd:6381"
    local stable="$2" joined=false

    get_cluster_info_with_retry() {
      case "$1" in
        redis-bbb-0|redis-ccc-0) printf 'cluster_state:fail\ncluster_known_nodes:1\ncluster_slots_assigned:0\ncluster_current_epoch:0\ncluster_my_epoch:0\n' ;;
        *) printf 'cluster_state:ok\ncluster_known_nodes:3\ncluster_slots_assigned:16384\n' ;;
      esac
    }
    sync_acl_for_redis_cluster_shard() { :; }
    init_current_comp_default_nodes_for_scale_out() {
      scale_out_shard_default_primary_node=(["$CURRENT_SHARD_POD_NAME_LIST"]="$CURRENT_SHARD_POD_NAME_LIST:6379")
      scale_out_shard_default_other_nodes=()
    }
    get_cluster_id() { echo new-id; }
    check_slots_covered() {
      [[ "$stable" == yes && "$1" == redis-ddd-0:6381 && "$2" == 6381 ]] ||
        [[ "$joined" == true && "$1" == "$CURRENT_SHARD_POD_NAME_LIST:6379" ]]
    }
    get_cluster_nodes_info() {
      [[ "$1" == redis-ddd-0 && "$2" == 6381 ]] || return 1
      echo "old-id 10.0.0.4:6381@16381 myself,master - 0 0 1 connected 0-5460"
    }
    fix_cluster_slots() { echo unexpected-repair >&2; return 1; }
    forget_fail_node_when_cluster_is_ok() { :; }
    scale_out_shard_primary_join_cluster() {
      echo "join $1 via $2"
      joined=true
    }
    count_node_slots() { echo 0; }
    scale_out_shard_reshard() { echo "reshard $1"; }

    initialize_or_scale_out_redis_cluster
  }

  Context "redis-cluster6-manage.sh"
    Include ../redis-cluster-scripts/redis-cluster6-manage.sh

    Parameters
      bbb
      ccc
    End
    It "admits $1 via a stable member"
      When call provision_shard "$1" yes
      The status should be success
      The stdout should include "join redis-$1-0:6379 via 10.0.0.4:6381"
      The stderr should be blank
    End

    It "defers $1 without repair or membership changes if no peer is stable"
      When call provision_shard "$1" no
      The status should be failure
      The stderr should include "defer"
      The stderr should not include "unexpected-repair"
      The stdout should not include "join "
      The stdout should not include "reshard "
    End
  End

  Context "redis-cluster-manage.sh"
    Include ../redis-cluster-scripts/redis-cluster-manage.sh

    Parameters
      bbb
      ccc
    End
    It "admits $1 via a stable member"
      When call provision_shard "$1" yes
      The status should be success
      The stdout should include "join redis-$1-0:6379 via 10.0.0.4:6381"
      The stderr should be blank
    End

    It "defers $1 without repair or membership changes if no peer is stable"
      When call provision_shard "$1" no
      The status should be failure
      The stderr should include "defer"
      The stderr should not include "unexpected-repair"
      The stdout should not include "join "
      The stdout should not include "reshard "
    End
  End
End
