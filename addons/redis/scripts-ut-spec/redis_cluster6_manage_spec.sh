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

  Describe "fresh cluster preflight"
    get_configured_announce_ip() { echo "$1"; }
    check_initialize_nodes_ready() { checks+="ready$# "; }
    redis_cluster_cli() {
      [[ $* == *DBSIZE ]] || return 1
      if [[ $2 == b-0 ]]; then echo 1; else echo 0; fi
    }
    create_redis_cluster() { checks+=create; return 1; }

    It "checks readiness and blocks creation on a nonempty primary"
      KB_CLUSTER_POD_NAME_LIST=a-0,b-0,c-0,a-1
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      declare -gA initialize_redis_cluster_primary_nodes initialize_redis_cluster_secondary_nodes initialize_pod_name_to_advertise_host_port_map
      initialize_redis_cluster_primary_nodes[stale]=stale:6379
      initialize_redis_cluster_secondary_nodes[stale]=stale:6379
      initialize_pod_name_to_advertise_host_port_map[stale]=stale:6379
      checks=""
      When call initialize_redis_cluster
      The status should eq 1
      The variable checks should equal "ready3 ready1 "
      The variable initialize_pod_name_to_advertise_host_port_map[stale] should be blank
      The stderr should include "b-0:6379"
    End
  End

  Describe "initial Redis 5/6 secondaries on a shared host"
    get_configured_announce_ip() { echo 10.0.0.1; }
    get_joined_primary_id() { echo primary; }
    get_cluster_nodes_info() {
      echo "primary 10.0.0.1:7000@17000 myself,master - 0 1 1 connected 0-5460"
      echo "other 10.0.0.1:7002@17002 slave primary 0 1 1 connected"
      if [[ $joined == yes ]]; then
        echo "replica 10.0.0.1:7001@17001 slave primary 0 1 1 connected"
      fi
    }
    secondary_replicated_to_primary() { echo "$1" >&2; }
    verify_secondary_in_all_primaries() { [[ "$1" == 10.0.0.1:7001 ]]; }

    Parameters
      yes ""
      no 10.0.0.1:7001
    End

    It "checks the full ip:port on re-entry with replica present=$1"
      KB_CLUSTER_POD_NAME_LIST=a-0,b-0,c-0,a-1
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      ALL_SHARDS_ADVERTISED_PORT="a@a-svc-0:7000,a-svc-1:7001.b@b-svc-0:7003.c@c-svc-0:7004"
      joined=$1
      When call join_initial_secondary_nodes
      The status should be success
      The stderr should eq "$2"
      The output should include "verified in all primaries"
    End
  End

  Describe "interrupted initial replica join"
    setup_join() {
      calls=$(mktemp)
      network_mode=default
      initialize_redis_cluster_primary_nodes=([a-0]=a:6379 [b-0]=b:6379 [c-0]=c:6379)
      initialize_redis_cluster_secondary_nodes=([a-1]=10.0.0.1:7001)
      initialize_pod_name_to_advertise_host_port_map[a-0]=a:6379
    }
    Before "setup_join"
    cleanup_join() { rm -f "$calls"; }
    After "cleanup_join"

    prepare_initialize_nodes() { :; }
    get_joined_primary_id() { echo "$1-id"; }
    secondary_replicated_to_primary() { echo add-node >> "$calls"; return 1; }
    sleep_when_ut_mode_false() {
      if [[ $scenario == catchup && $1 == 3 ]]; then echo polled >> "$calls"; fi
    }

    get_cluster_nodes_info() {
      local role="master -"
      echo "a-id 10.0.0.1:6379@16379 master - 0 1 1 connected 0-5460"
      if [[ "$1:$2" == 10.0.0.1:7001 ]]; then
        role="myself,master -"
      elif [[ $scenario == wrong && $1 == b ]]; then
        role="slave b-id"
      elif [[ $scenario == wrong || ( $scenario == @(lag|catchup) && $1 != b ) ]] || grep -Eq 'REPLICATE|polled' "$calls"; then
        role="slave a-id"
      fi
      printf 'replica 10.0.0.1:7001@17001 %s 0 1 1 connected\r\n' "$role"
    }

    redis-cli() {
      [[ $REDISCLI_AUTH == "$REDIS_DEFAULT_PASSWORD" ]] || return 1
      case "$*" in
        "--tls -h 10.0.0.1 -p 7001 DBSIZE")
          printf 'DBSIZE' >> "$calls"
          if [[ $scenario == data ]]; then echo 1; else echo 0; fi ;;
        "--tls -h 10.0.0.1 -p 7001 CLUSTER REPLICATE a-id")
          printf ' REPLICATE' >> "$calls"
          printf 'OK\r\n'
          [[ $scenario != failed ]] ;;
        *) return 1 ;;
      esac
    }

    retry_join() {
      local scenario=$1 ut_mode=false REDIS_DEFAULT_PASSWORD='replica-secret' REDIS_CLI_TLS_CMD=--tls rc=0
      set -x
      join_initial_secondary_nodes || rc=$?
      [[ $- == *x* ]] || return 9
      set +x
      return "$rc"
    }

    Parameters
      empty 0 "DBSIZE REPLICATE"
      data 1 "DBSIZE"
      failed 1 "DBSIZE REPLICATE"
      lag 1 ""
      catchup 0 polled
      wrong 1 ""
    End

    It "completes an interrupted add-node only after verifying replication ($1)"
      When run retry_join "$1"
      The status should eq "$2"
      The stdout should not include "replica-secret"
      The stderr should not include "replica-secret"
      The contents of file "$calls" should equal "$3"
    End
  End

  Describe "postProvision routing"
    check_cluster_initialized() { return "$probe"; }
    initialize_redis_cluster() { actions+=create; }
    sync_acl_for_redis_cluster_shard() { actions+=acl; [[ "$scenario" != acl-failure ]]; }
    scale_out_redis_cluster_shard() { actions+=" scale"; }
    join_initial_secondary_nodes() { actions+="join"; [[ "$scenario" != join-failure ]]; }
    check_slots_covered() { actions+=" check $*"; [[ "$scenario" != unstable ]]; }
    get_cluster_info_with_retry() {
      [[ "$1:$2" == a-0.example:7100 ]] || return 1
      case "$scenario" in
        down) return 1 ;;
        fresh) echo cluster_known_nodes:1 ;;
        *) echo cluster_known_nodes:4 ;;
      esac
    }
    get_cluster_id() { echo owner; }
    count_node_slots() {
      case "$scenario" in
        zero) echo 0 ;;
        partial) echo 4095 ;;
        invalid) echo invalid ;;
        *) echo 4096 ;;
      esac
    }

    Parameters
      a 1 fresh 0 create
      b 1 fresh 0 ""
      a 2 down 1 ""
      b 2 down 1 ""
      b 0 healthy 0 "acl scale"
      b 0 acl-failure 1 acl
      a 0 fresh 0 "acl scale"
      a 0 zero 0 "acl scale"
      a 0 partial 0 "acl scale"
      a 0 healthy 0 "join check a-0.example:7100 7100"
      a 0 join-failure 1 join
      a 0 unstable 1 "join check a-0.example:7100 7100"
      a 0 down 1 ""
      a 0 invalid 1 ""
      a 0 bad-port 1 ""
    End

    It "routes shard $1 with probe $2 and $3"
      CURRENT_SHARD_COMPONENT_SHORT_NAME=$1
      ALL_SHARDS_COMPONENT_SHORT_NAMES="d:d,b:b,a:a,c:c"
      CURRENT_SHARD_POD_FQDN_LIST="a-1.example,a-0.example"
      REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a:7100"
      probe=$2 scenario=$3 actions=""
      if [[ "$scenario" == bad-port ]]; then
        REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a:invalid"
        get_cluster_info_with_retry() { echo cluster_known_nodes:1; }
      fi
      When call initialize_or_scale_out_redis_cluster
      The status should eq "$4"
      The variable actions should equal "$5"
      The stdout should not include "Sleeping"
      The stderr should not include "syntax error"
    End
  End

  Describe "scale-out without automatic cluster repair"
    init_other_components_and_pods_info() { other_component_nodes=(new:6379 old:6379); }
    init_current_comp_default_nodes_for_scale_out() { scale_out_shard_default_primary_node[x]=x:6379; }
    get_cluster_id() { echo primary; [[ $scenario != id-failure ]]; }
    check_slots_covered() {
      [[ $scenario == unstable && $checked != yes ]] || return 1
      checked=yes
    }
    check_current_shard_other_nodes_are_joined() { :; }
    count_node_slots() { echo 4096; }
    find_exist_available_node() { echo old:6379; return 1; }
    fix_unstable_cluster_and_defer() { echo "unexpected fix" >&2; }
    scale_out_shard_primary_join_cluster() { echo "unexpected join" >&2; }
    scale_out_shard_reshard() { echo "unexpected reshard" >&2; }
    forget_fail_node_when_cluster_is_ok() { echo "unexpected forget" >&2; }

    Parameters
      unstable "not stable"
      id-failure "cluster id"
      anchor-failure "No exist available node"
    End

    It "stops before repair, join or reshard on $1"
      scenario=$1
      CURRENT_SHARD_COMPONENT_SHORT_NAME=x CURRENT_SHARD_COMPONENT_NAME=x
      CURRENT_SHARD_POD_NAME_LIST=x-0 KB_CLUSTER_POD_NAME_LIST=x-0,b-0,c-0,d-0
      KB_CLUSTER_POD_FQDN_LIST=$KB_CLUSTER_POD_NAME_LIST
      When call scale_out_redis_cluster_shard
      The status should eq 1
      The stderr should include "$2"
      The stderr should not include "unexpected"
      The stdout should include "default primary"
    End
  End

  It "avoids POSIX character classes in the ACL parser for mawk 1.3.3"
    When call declare -f sync_acl_for_redis_cluster_shard
    The output should not include "[:"
  End

  Describe "ACL synchronization under xtrace"
    get_cluster_info_with_retry() {
      case "$1:$2" in
        src-0:7100) printf 'cluster_state:ok:extra\r\n' ;;
        src-1:7100) printf 'other_cluster_state:ok\r\ncluster_state:ok \r\n' ;;
      esac
    }
    redis-cli() {
      case "$*" in
        *"src-1"*"ACL LIST") printf 'user default on\r\n\r\nuser app on >rule-secret ~* +get\r\n' ;;
        *"dst-0 -p 7200 ACL SETUSER app on >rule-secret ~* +get") printf 'OK\r\n' ;;
        *"dst-0 -p 7200 ACL SAVE") printf '%s\r\n' "$save_reply" ;;
        *) echo "unexpected ACL command" >&2; return 1 ;;
      esac
    }
    traced_acl() {
      local ut_mode=false REDIS_DEFAULT_PASSWORD='acl-secret' rc=0
      local KB_CLUSTER_POD_FQDN_LIST=dst-0,src-0,src-1 CURRENT_SHARD_POD_FQDN_LIST=dst-0
      local REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=src:7100,dst:7200
      set -x
      sync_acl_for_redis_cluster_shard || rc=$?
      [[ $- == *x* ]] || return 9
      set +x
      echo "ACL returned $rc"
      return "$rc"
    }
    Parameters
      OK 0
      ERR 1
    End
    It "validates CRLF rules and restores tracing after SAVE replies $1"
      save_reply=$1
      When run traced_acl
      The status should eq "$2"
      The stdout should include "ACL returned $2"
      The stdout should not include "secret"
      The stderr should not include "secret"
      The stderr should not include "unexpected ACL command"
    End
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
