# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster6_manage_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster6 Manage Script Tests"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster6-manage.sh

  init() {
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file
  }
  AfterAll 'cleanup'

  Describe "scale_out_redis_cluster_shard() secondary membership detection"
    Context "when secondary is already in the cluster (Redis 6 IP-based detection)"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
        declare -gA scale_out_shard_default_other_nodes
        scale_out_shard_default_other_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
      }

      get_cluster_id() { echo "cluster_id_123"; }

      check_slots_covered() {
        if [ "$1" = "10.42.0.1:6379" ]; then return 0; else return 1; fi
      }

      check_current_shard_other_nodes_are_joined() { return 0; }

      count_node_slots() { echo "16384"; }

      check_node_in_cluster() {
        local node_name="$3"
        if [ "$node_name" = "10.42.0.2:6379" ]; then
          return 0
        fi
        if [ "$node_name" = "redis-shard-98x-1" ]; then
          echo "BUG: check_node_in_cluster received pod name instead of IP:port" >&2
          return 1
        fi
        return 1
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_LIST="shard-98x"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset CURRENT_SHARD_COMPONENT_NAME
        unset CURRENT_SHARD_POD_NAME_LIST
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "detects already-joined secondary by IP:port and skips re-adding"
        When call scale_out_redis_cluster_shard
        The status should be success
        The output should include "Secondary node redis-shard-98x-1 already joined the cluster, skip replicating to primary"
        The stderr should not include "BUG: check_node_in_cluster received pod name instead of IP:port"
      End
    End

    Context "when secondary is NOT in the cluster and needs to be added"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
        declare -gA scale_out_shard_default_other_nodes
        scale_out_shard_default_other_nodes["redis-shard-98x-1"]="10.42.0.3:6379"
      }

      get_cluster_id() { echo "cluster_id_456"; }

      check_slots_covered() { return 0; }

      check_current_shard_other_nodes_are_joined() { return 1; }

      check_node_in_cluster() { return 1; }

      secondary_replicated_to_primary() {
        if [ "$1" = "10.42.0.3:6379" ]; then
          return 0
        fi
        return 1
      }

      count_node_slots() { echo "16384"; }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_LIST="shard-98x"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset CURRENT_SHARD_COMPONENT_NAME
        unset CURRENT_SHARD_POD_NAME_LIST
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "adds secondary when it is not yet in the cluster"
        When call scale_out_redis_cluster_shard
        The status should be success
        The output should include "Redis cluster scale out shard secondary node redis-shard-98x-1 successfully"
      End
    End

    Context "regression: reverting to pod name breaks Redis 6 IP-based detection"
      init_current_comp_default_nodes_for_scale_out() {
        declare -gA scale_out_shard_default_primary_node
        scale_out_shard_default_primary_node["redis-shard-98x-0"]="10.42.0.1:6379"
        declare -gA scale_out_shard_default_other_nodes
        scale_out_shard_default_other_nodes["redis-shard-98x-1"]="10.42.0.2:6379"
      }

      get_cluster_id() { echo "cluster_id_789"; }

      check_slots_covered() {
        if [ "$1" = "10.42.0.1:6379" ]; then return 0; else return 1; fi
      }

      check_current_shard_other_nodes_are_joined() { return 1; }

      count_node_slots() { echo "16384"; }

      captured_node_name=""
      check_node_in_cluster() {
        captured_node_name="$3"
        if [ "$3" = "10.42.0.2:6379" ]; then
          return 0
        fi
        return 1
      }

      setup() {
        export CURRENT_SHARD_COMPONENT_SHORT_NAME="shard-98x"
        export CURRENT_SHARD_COMPONENT_NAME="redis-shard-98x"
        export CURRENT_SHARD_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_NAME_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_POD_FQDN_LIST="redis-shard-98x-0,redis-shard-98x-1"
        export KB_CLUSTER_COMPONENT_LIST="shard-98x"
        export SERVICE_PORT="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_SHARD_COMPONENT_SHORT_NAME
        unset CURRENT_SHARD_COMPONENT_NAME
        unset CURRENT_SHARD_POD_NAME_LIST
        unset KB_CLUSTER_POD_NAME_LIST
        unset KB_CLUSTER_POD_FQDN_LIST
        unset KB_CLUSTER_COMPONENT_LIST
        unset SERVICE_PORT
      }
      After "un_setup"

      It "passes IP:port to check_node_in_cluster even when check_current_shard_other_nodes_are_joined fails"
        When call scale_out_redis_cluster_shard
        The status should be success
        The output should include "Secondary node redis-shard-98x-1 already joined the cluster, skip replicating to primary"
      End
    End
  End

  Describe "initial secondary synchronization"
    gen_initialize_redis_cluster_primary_node() {
      declare -gA initialize_redis_cluster_primary_nodes=([a-0]=a:6379 [b-0]=b:6379 [c-0]=c:6379)
      declare -gA initialize_pod_name_to_advertise_host_port_map=([a-0]=a:6379 [b-0]=b:6379)
    }
    gen_initialize_redis_cluster_secondary_nodes() { :; }
    check_initialize_nodes_ready() { :; }
    create_redis_cluster() { :; }
    check_slots_covered() { :; }
    get_cluster_id() { echo id; }
    secondary_replicated_to_primary() { echo "add $1" >&2; }
    sleep_when_ut_mode_false() { echo "sleep $1" >&2; }
    verify_secondary_in_all_primaries() { echo "verify $1" >&2; }

    It "skips the wait without secondaries"
      declare -gA initialize_redis_cluster_secondary_nodes=()
      When call initialize_redis_cluster
      The status should be success
      The stdout should include "No secondary nodes to initialize"
      The stderr should be blank
    End

    It "adds both secondaries before one wait and verifies each IP"
      declare -gA initialize_redis_cluster_secondary_nodes=([a-1]=10.0.0.1:7001 [b-1]=10.0.0.2:7002)
      # Follow the array's iteration order, which varies across Bash versions.
      endpoints=("${initialize_redis_cluster_secondary_nodes[@]}")
      expected=$(printf 'add %s\nadd %s\nsleep 5\nverify %s\nverify %s' "${endpoints[@]}" "${endpoints[@]%:*}")
      When call initialize_redis_cluster
      The status should be success
      The stderr should eq "$expected"
      The stdout should include "initialized all secondary nodes successfully"
    End
  End

  Describe "initialize_or_scale_out_redis_cluster()"
    check_cluster_initialized() { return "$probe_status"; }
    initialize_redis_cluster() { calls+="create"; return "$operation_status"; }
    sync_acl_for_redis_cluster_shard() { calls+="acl "; }
    scale_out_redis_cluster_shard() { calls+="scale"; return "$operation_status"; }

    Parameters
      1 shard-a 0 "create"    0
      1 shard-b 0 ""          1
      1 ""      0 ""          1
      2 shard-a 0 ""          1
      0 shard-a 0 "acl scale" 0
      1 shard-a 1 "create"    1
      0 shard-b 1 "acl scale" 1
    End

    It "routes state $1 on '$2' to '$4' and propagates operation status $3"
      probe_status=$1
      CURRENT_SHARD_COMPONENT_SHORT_NAME=$2
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-b:b,shard-a:a"
      operation_status=$3
      calls=""
      When call initialize_or_scale_out_redis_cluster
      The status should eq "$5"
      The variable calls should eq "$4"
      The stdout should be defined
      The stderr should be defined
    End
  End

  It "retries a non-first shard after interrupted bootstrap and attaches its missing replica only once"
    ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-b:b,shard-a:a,shard-c:c"
    KB_CLUSTER_COMPONENT_LIST="shard-a,shard-b,shard-c"
    KB_CLUSTER_POD_NAME_LIST="shard-a-0,shard-a-1,shard-b-0,shard-b-1,shard-c-0,shard-c-1"
    KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
    SERVICE_PORT=6379
    probe_status=1 joined="" calls=""
    check_cluster_initialized() { return "$probe_status"; }
    check_initialize_nodes_ready() { :; }
    create_redis_cluster() { calls+=" create"; probe_status=0; }
    check_slots_covered() { :; }
    count_node_slots() { echo 5461; }
    redis_config_get() {
      local -A subnet=([shard-a]=1 [shard-b]=2 [shard-c]=3)
      printf 'cluster-announce-ip\n10.0.%s.%s\n' "${subnet[${1%-*}]}" "${1##*-}"
    }
    get_cluster_id() { echo "id-$1"; }
    get_cluster_nodes_info() { echo "$joined"; }
    check_node_in_cluster() { [[ "$3" = "$joined" ]]; }
    sync_acl_for_redis_cluster_shard() { :; }
    scale_out_shard_primary_join_cluster() { calls+=" join"; }
    scale_out_shard_reshard() { calls+=" reshard"; }
    fix_cluster_slots() { calls+=" fix"; }
    secondary_replicated_to_primary() {
      if [[ "$CURRENT_SHARD_COMPONENT_SHORT_NAME" = shard-a ]]; then
        [[ "$1" != "10.0.2.1:6379" ]]
        return
      fi
      calls+=" add $*"
      joined=$1
    }

    retry_bootstrap() {
      local rc
      for CURRENT_SHARD_COMPONENT_SHORT_NAME in shard-b shard-a shard-b shard-b; do
        CURRENT_SHARD_COMPONENT_NAME=$CURRENT_SHARD_COMPONENT_SHORT_NAME
        CURRENT_SHARD_POD_NAME_LIST="$CURRENT_SHARD_COMPONENT_NAME-0,$CURRENT_SHARD_COMPONENT_NAME-1"
        CURRENT_SHARD_POD_FQDN_LIST=$CURRENT_SHARD_POD_NAME_LIST
        rc=0
        initialize_or_scale_out_redis_cluster || rc=$?
        calls+=" $CURRENT_SHARD_COMPONENT_SHORT_NAME=$rc"
      done
    }
    When call retry_bootstrap
    The variable calls should eq " shard-b=1 create shard-a=1 add 10.0.2.1:6379 10.0.2.0:6379 id-10.0.2.0 shard-b=0 shard-b=0"
    The stderr should include "only shard-a initializes it; waiting for retry"
    The stderr should include "Failed to initialize the secondary node shard-b-1"
    The stdout should include "Secondary node shard-b-1 already joined the cluster"
  End

  Describe "sync_acl_for_redis_cluster_shard() (Redis 6)"
    # Contract mirrors redis_cluster_manage_spec.sh: only a pod reporting
    # cluster_state "ok" with a successful ACL LIST may be trusted; otherwise
    # fail closed instead of silently skipping ACL sync (which would leave a
    # scaled-out Redis 6 shard without the cluster's custom ACL users).
    get_pod_service_port_by_network_mode() {
      echo "6379"
    }

    setup_sync_acl() {
      export KB_CLUSTER_POD_FQDN_LIST="src-0,src-1"
      export CURRENT_SHARD_POD_FQDN_LIST="dst-0"
      export SERVICE_PORT="6379"
      export REDIS_DEFAULT_PASSWORD=""
    }
    Before "setup_sync_acl"

    un_setup_sync_acl() {
      unset KB_CLUSTER_POD_FQDN_LIST CURRENT_SHARD_POD_FQDN_LIST SERVICE_PORT REDIS_DEFAULT_PASSWORD
    }
    After "un_setup_sync_acl"

    Context "when reachable pods never report cluster_state ok"
      get_cluster_info_with_retry() {
        echo ""
        return 0
      }

      It "fails closed instead of silently skipping ACL sync"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules for redis cluster shard..."
        The stderr should include "Failed to get ACL LIST from other shard pods"
      End
    End

    Context "when the source pod is ok but ACL LIST fails"
      get_cluster_info_with_retry() {
        printf 'cluster_state:ok\n'
        return 0
      }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) return 1 ;;
          *) echo "OK" ;;
        esac
      }

      It "does not treat a failed ACL LIST as 'no rules'; fails closed"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules for redis cluster shard..."
        The stderr should include "Failed to get ACL LIST from other shard pods"
      End
    End

    Context "when only the target shard can answer"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'user default on nopass ~* +@all\n'; }
      test_only_target() {
        KB_CLUSTER_POD_FQDN_LIST="dst-0"
        sync_acl_for_redis_cluster_shard
      }
      It "does not select itself as an ACL source"
        When run test_only_target
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when no target pod is available"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'user default on nopass ~* +@all\n'; }
      test_no_target() {
        CURRENT_SHARD_POD_FQDN_LIST=""
        sync_acl_for_redis_cluster_shard
      }
      It "does not report success without targets"
        When run test_no_target
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Missing ACL target"
      End
    End

    Context "when the CLI reports a Redis error but exits zero"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { printf 'NOPERM this user has no permissions to run the command\n'; }

      It "does not treat the error as an empty user list"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when the list is empty despite a successful exit"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() { return 0; }

      It "requires the default user before accepting a source"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to get ACL LIST"
      End
    End

    Context "when a target rejects the ACL write"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser app on nopass ~* +get\n' ;;
          *"ACL SETUSER"*) echo "ERR rejected" ;;
          *) echo "OK" ;;
        esac
      }
      It "does not proceed after a failed SETUSER"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to apply ACL"
      End
    End

    Context "when a target cannot persist updated ACLs"
      get_cluster_info_with_retry() { printf 'cluster_state:ok\n'; }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser app on nopass ~* +get\n' ;;
          *"ACL SAVE"*) return 1 ;;
          *) echo "OK" ;;
        esac
      }
      It "requires a successful ACL SAVE"
        When run sync_acl_for_redis_cluster_shard
        The status should be failure
        The stdout should include "Sync ACL rules"
        The stderr should include "Failed to save ACL"
      End
    End

    Context "when a Redis 5 shard has no ACL support"
      redis-cli() { echo "unexpected command" >&2; return 1; }
      get_cluster_info_with_retry() { return 1; }
      It "skips ACL synchronization on Redis 5 only"
        export SERVICE_VERSION=5.0.12
        When run sync_acl_for_redis_cluster_shard
        The status should be success
        The stdout should include "Redis 5"
        The stderr should be blank
      End
    End

    Context "when a source pod returns ACL rules (happy path)"
      get_cluster_info_with_retry() {
        printf 'cluster_state:ok\n'
        return 0
      }
      redis-cli() {
        case "$*" in
          *"ACL LIST"*) printf 'user default on nopass ~* +@all\nuser appuser on >secret ~* +@all\n' ;;
          *) echo "OK" ;;
        esac
      }

      It "syncs non-default ACL users without failing"
        When run sync_acl_for_redis_cluster_shard
        The status should be success
        The stdout should include "Sync ACL rules for redis cluster shard..."
        The stderr should not include "Failed to get ACL LIST from other shard pods"
      End
    End
  End
End
