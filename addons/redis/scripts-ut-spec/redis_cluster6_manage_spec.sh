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
  It "fails the replica map when the advertised port is missing"
    KB_CLUSTER_POD_NAME_LIST=redis-shard-a-0,redis-shard-a-1
    KB_CLUSTER_POD_FQDN_LIST=redis-shard-a-0.ns,redis-shard-a-1.ns
    ALL_SHARDS_ADVERTISED_PORT=shard-a@redis-shard-a-redis-advertised-0:31000
    redis_config_get() { printf 'cluster-announce-ip\n10.0.0.1\n'; }
    When call gen_initialize_redis_cluster_secondary_nodes
    The status should eq 1
    The stderr should include "Advertised port not found"
  End

  Describe "initialize_redis_cluster_on_first_shard()"
    declare -gA initialize_redis_cluster_primary_nodes
    check_cluster_initialized() { actions+="probe "; return "$cluster_rc"; }
    gen_initialize_redis_cluster_primary_node() {
      initialize_redis_cluster_primary_nodes=([a]=a:6379 [b]=b:6379 [c]=c:6379)
    }
    gen_initialize_redis_cluster_secondary_nodes() { return 0; }
    check_initialize_nodes_ready() { return 0; }
    redis-cli() {
      [[ "$*" == *DBSIZE* ]] || return 1
      echo "$dbsize"
      [[ "$dbsize" != error ]]
    }
    create_redis_cluster() { actions+="create "; }
    check_slots_covered() { return 0; }
    join_initial_secondary_nodes() { actions+="join "; return "$join_rc"; }
    get_cluster_info_with_retry() {
      [[ "$1" == redis-shard-1-0.ns && "$mock_known" != error ]] || return 1
      echo "cluster_known_nodes:$mock_known"
    }
    get_cluster_id() { echo "$id"; }
    count_node_slots() { echo "$mock_slots"; }

    # Case, self, cluster status, DBSIZE, known nodes, ID, slots, join status, expected status and calls.
    Parameters
      "non-first"    shard-z 1 0     1     id 0   0 0 ""
      "uncertain"    shard-1 2 0     1     id 0   0 1 "probe "
      "nonempty"     shard-1 1 1     1     id 0   0 1 "probe "
      "db-error"     shard-1 1 error 1     id 0   0 1 "probe "
      "fresh"        shard-1 1 0     1     id 0   0 0 "probe create join "
      "probe-error"  shard-1 0 0     error id 0   0 1 "probe "
      "bad-info"     shard-1 0 0     bad   id 0   0 1 "probe "
      "missing-id"   shard-1 0 0     4     "" 0   0 1 "probe "
      "bad-slots"    shard-1 0 0     4     id bad 0 1 "probe "
      "new-first"    shard-1 0 0     1     id 0   0 0 "probe "
      "zero-slots"   shard-1 0 0     4     id 0   0 0 "probe "
      "resume"       shard-1 0 9     4     id 1   0 0 "probe join "
      "join-error"   shard-1 0 0     4     id 1   1 1 "probe join "
      "missing-self" ""      0 0     4     id 1   0 1 ""
    End

    It "handles $1 without invoking scale-out"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-z:shard-z,shard-1:shard-1"
      CURRENT_SHARD_COMPONENT_SHORT_NAME="$2"
      CURRENT_SHARD_POD_NAME_LIST=redis-shard-1-1,redis-shard-1-0
      CURRENT_SHARD_POD_FQDN_LIST=redis-shard-1-1.ns,redis-shard-1-0.ns
      KB_CLUSTER_POD_FQDN_LIST="$CURRENT_SHARD_POD_FQDN_LIST,redis-shard-z-0.ns"
      SERVICE_PORT=6379
      cluster_rc="$3" dbsize="$4" mock_known="$5" id="$6" mock_slots="$7" join_rc="$8" actions=""
      scale_out_redis_cluster_shard() { actions+="scale "; }
      When call initialize_redis_cluster_on_first_shard
      The status should eq "$9"
      The variable actions should eq "${10}"
      The stdout should not include "scale out"
      The stderr should not include "replicate "
    End
  End

  Describe "join_initial_secondary_nodes()"
    declare -gA initialize_redis_cluster_primary_nodes initialize_redis_cluster_secondary_nodes
    declare -gA initialize_pod_name_to_advertise_host_port_map
    gen_initialize_redis_cluster_primary_node() {
      initialize_redis_cluster_primary_nodes[redis-a-0]=10.0.0.1:31000
      initialize_pod_name_to_advertise_host_port_map[redis-a-0]=10.0.0.1:31000
      [[ "$scenario" != map-error ]]
    }
    gen_initialize_redis_cluster_secondary_nodes() {
      initialize_redis_cluster_secondary_nodes[redis-a-1]=10.0.0.1:31001
    }
    get_cluster_info_with_retry() {
      [[ "$scenario" != unreachable ]] || return 1
      if [[ "$scenario" == new ]]; then echo cluster_known_nodes:1; else echo cluster_known_nodes:4; fi
    }
    get_cluster_id() { [[ "$scenario" == no-id ]] || echo primary; }
    count_node_slots() {
      if [[ "$scenario" == zero ]]; then echo 0; else echo 5000; fi
    }
    secondary_replicated_to_primary() {
      echo "replicate $1 $2 $3" >&2
      [[ "$1" == 10.0.0.1:31001 && "$2" == 10.0.0.1:31000 && "$3" == primary ]]
    }

    It "does not add a replica when the membership query fails"
      scenario=resume
      get_cluster_nodes_info() { return 1; }
      When call join_initial_secondary_nodes
      The status should eq 1
      The stderr should include "Failed to get cluster nodes info"
      The stderr should not include "replicate "
    End

    check_node_in_cluster() {
      lookups+="$3 "
      [[ "$scenario" == joined || "$lookups" == "$3 $3 " ]]
    }

    Context "when a replica must not be added"
      Parameters
        "map-error"   1 ""
        "unreachable" 1 ""
        "no-id"       1 ""
        "new"         0 ""
        "zero"        0 ""
        "joined"      0 "10.0.0.1:31001 "
      End

      It "handles $1 without adding a replica"
        scenario="$1" lookups=""
        When call join_initial_secondary_nodes
        The status should eq "$2"
        The variable lookups should eq "$3"
        The stderr should not include "replicate "
        The stdout should not include "initialized secondary"
      End
    End

    It "rebuilds stale maps and uses the same identity for membership and verification"
      scenario=resume lookups=""
      initialize_redis_cluster_secondary_nodes[stale-1]=invalid
      When call join_initial_secondary_nodes
      The status should eq 0
      The stderr should include "replicate 10.0.0.1:31001 10.0.0.1:31000 primary"
      The variable lookups should eq "10.0.0.1:31001 10.0.0.1:31001 "
      The stdout should include "successfully"
    End
  End

  Describe "verify_secondary_in_all_primaries()"
    get_cluster_info_with_retry() {
      case "$1" in
        empty) echo cluster_known_nodes:1 ;;
        bad) echo cluster_known_nodes:invalid ;;
        offline) return 1 ;;
        *) echo cluster_known_nodes:4 ;;
      esac
    }
    get_cluster_id() { [[ "$1" == missing ]] || echo id; }
    count_node_slots() {
      case "$1" in
        zero) echo 0 ;;
        error) echo 0; return 1 ;;
        malformed) echo invalid ;;
        *) echo 5 ;;
      esac
    }
    check_node_in_cluster() { checked+="$1 "; }

    Parameters
      "empty" 0
      "zero" 0
      "bad" 1
      "offline" 1
      "missing" 1
      "error" 1
      "malformed" 1
    End

    It "filters $1 only on confirmed state and stops on probe errors"
      checked=""
      When call verify_secondary_in_all_primaries replica active:6379 "$1:6379"
      The status should eq "$2"
      The variable checked should eq "active "
      The stderr should not include "after retry"
    End
  End

  Describe "NodePort and hostNetwork replicas on the same Node IP"
    get_cluster_info_with_retry() { echo cluster_known_nodes:4; }
    get_cluster_nodes_info() {
      printf '%s\n' "p 10.0.0.1:31000@41000 myself,master - 0 0 1 connected 0-5000" \
        "r 10.0.0.1:31002@41002 slave p 0 0 1 connected"
    }

    It "verifies the exact endpoint"
      When call verify_secondary_in_all_primaries 10.0.0.1:31002 10.0.0.1:31000
      The status should eq 0
    End

    It "rejects a peer on another port"
      When call verify_secondary_in_all_primaries 10.0.0.1:31001 10.0.0.1:31000
      The status should eq 1
      The stderr should include "10.0.0.1:31001 not found"
    End
  End

  Describe "add_redis_cluster_shard()"
    copy_redis_cluster_acl() { calls+=acl; return "$acl_status"; }
    scale_out_redis_cluster_shard() { calls+=scale; return "$scale_status"; }

    Parameters
      "short-name" shard-new 0 0 1 ""
      "acl-error" redis-shard-new 1 0 1 acl
      "matched" redis-shard-new 0 0 0 aclscale
      "unset" unset 0 0 0 aclscale
      "scale-error" redis-shard-new 0 1 1 aclscale
      "redis5" redis-shard-new 1 0 0 scale
    End

    It "handles $1 and preserves ACL-before-join ordering"
      CURRENT_SHARD_COMPONENT_NAME=redis-shard-new
      SERVICE_VERSION=6.0.20
      [[ "$1" != redis5 ]] || SERVICE_VERSION=5.0.12
      KB_ADD_SHARD_NAME="$2"
      [[ "$2" != unset ]] || unset KB_ADD_SHARD_NAME
      calls="" acl_status="$3" scale_status="$4"
      When call add_redis_cluster_shard
      The status should eq "$5"
      The variable calls should eq "$6"
      The stderr should not include "command not found"
    End
  End

  Describe "Redis 6 shardAdd forgets a failed node"
    copy_redis_cluster_acl() { return 0; }
    init_current_comp_default_nodes_for_scale_out() {
      declare -gA scale_out_shard_default_primary_node=([redis-new-0]=10.0.0.4:6379)
    }
    get_cluster_id() { echo newnode; }
    check_slots_covered() { [[ "$joined" == true ]]; }
    find_exist_available_node() { echo 10.0.0.1:6379; }
    get_cluster_info_with_retry() { echo "cluster_state:ok"; }
    get_cluster_nodes_info() { echo "dead 10.0.0.2:6379@16379 master,fail - 0 0 1 disconnected"; }
    timeout() { shift; "$@"; }
    redis-cli() {
      [[ "$*" == "-p 6379 --cluster call 10.0.0.1:6379 cluster forget dead -a $REDIS_DEFAULT_PASSWORD" ]] && echo OK
    }
    scale_out_shard_primary_join_cluster() { joined=true; }
    count_node_slots() { echo 0; }
    scale_out_shard_reshard() { return 0; }

    Parameters
      redis
      cluster
    End

    It "masks the authentication argument in the forget log with $1"
      CURRENT_SHARD_COMPONENT_NAME=redis-new
      CURRENT_SHARD_COMPONENT_SHORT_NAME=new
      KB_ADD_SHARD_NAME=redis-new
      CURRENT_SHARD_POD_NAME_LIST=redis-new-0
      KB_CLUSTER_POD_NAME_LIST=redis-a-0,redis-b-0,redis-c-0,redis-new-0
      KB_CLUSTER_POD_FQDN_LIST="$KB_CLUSTER_POD_NAME_LIST"
      KB_CLUSTER_COMPONENT_LIST=a,b,c,new
      SERVICE_PORT=6379 SERVICE_VERSION=6.0.20
      REDIS_DEFAULT_PASSWORD="$1" REDIS_CLI_TLS_CMD="" joined=false
      When call add_redis_cluster_shard
      The status should eq 0
      The stdout should include "forget node command: timeout"
      The stdout should include "--cluster call 10.0.0.1:6379 cluster forget dead -a ********"
      The stdout should include "OK"
      The stdout should not include "-a $1"
      The stderr should not include "-a $1"
    End
  End

  Describe "scale_out_redis_cluster_shard() retries without fixing slots"
    init_current_comp_default_nodes_for_scale_out() {
      declare -gA scale_out_shard_default_primary_node
      scale_out_shard_default_primary_node[redis-new-0]=new:6379
    }
    get_cluster_id() {
      [[ "$scenario" == no-id ]] || echo node
      [[ "$scenario" != id-error ]]
    }
    check_slots_covered() {
      checks=$((checks + 1))
      [[ "$scenario" != no-anchor && ( "$scenario" != unstable || "$checks" == 1 ) ]]
    }
    find_exist_available_node() { return 0; }
    check_current_shard_other_nodes_are_joined() { return 0; }
    count_node_slots() { echo 4096; }
    fix_unstable_cluster_and_defer() { writes+=fix; }
    fix_cluster_slots() { writes+=fix; }
    scale_out_shard_reshard() { writes+=reshard; }
    scale_out_shard_primary_join_cluster() { writes+="join"; }

    Parameters
      "no-anchor" 1
      "unstable" 1
      "no-id" 1
      "id-error" 1
      "complete" 0
    End

    It "handles $1 with no fix, duplicate join or unnecessary reshard"
      CURRENT_SHARD_COMPONENT_NAME=redis-new
      CURRENT_SHARD_COMPONENT_SHORT_NAME=new
      CURRENT_SHARD_POD_NAME_LIST=redis-new-0
      KB_CLUSTER_POD_NAME_LIST=redis-a-0,redis-b-0,redis-c-0,redis-new-0
      KB_CLUSTER_POD_FQDN_LIST="$KB_CLUSTER_POD_NAME_LIST"
      KB_CLUSTER_COMPONENT_LIST=a,b,c,new
      SERVICE_PORT=6379
      checks=0 writes="" scenario="$1"
      When call scale_out_redis_cluster_shard
      The status should eq "$2"
      The variable writes should eq ""
      The stdout should include "scale out shard default primary"
      The stderr should not include "cluster fix"
    End
  End
End
