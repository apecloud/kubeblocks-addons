# shellcheck shell=bash
# ShellSpec invokes hooks and mocks indirectly.
# shellcheck disable=SC2034,SC2329

# we need bash 4 or higher to run this script in some cases
should_skip_when_shell_type_and_version_invalid() {
  # validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
  if validate_shell_type_and_version "bash" 4 &>/dev/null; then
    # should not skip
    return 1
  fi
  echo "falkordb_start_spec.sh skip case because dependency bash version 4 or higher is not installed."
  return 0
}

# shellcheck disable=SC1091
source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "FalkorDB Start Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include ../scripts/falkordb-start.sh
  Include $common_library_file

  init() {
    # override name of redis related file defined in falkordb-start.sh because default conf /etc/redis/redis.conf does not exist
    redis_real_conf="./redis.conf"
    redis_extra_conf="./redis-extra.conf"
    redis_acl_file="./users.acl"
    redis_acl_file_bak="./users.acl.bak"
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f "$redis_real_conf";
    rm -f "$redis_extra_conf";
    rm -f "$redis_acl_file";
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "extract_obj_ordinal()"
    It "extracts ordinal from object name correctly"
      When call extract_obj_ordinal "pod-name-2"
      The status should be success
      The stdout should eq "2"
      The stderr should eq ""
    End

    It "extracts ordinal from object name with different format"
      When call extract_obj_ordinal "3"
      The stdout should eq "3"
      The stderr should eq ""
    End
  End

  Describe "load_redis_template_conf()"
    setup() {
      echo "" > "$redis_extra_conf"
    }
    Before 'setup'
    It "appends include directive to redis.conf"
      When call load_redis_template_conf
      The contents of file "$redis_real_conf" should include "include /etc/conf/redis.conf"
      The contents of file "$redis_real_conf" should include "include $redis_extra_conf"
    End
  End

  Describe "build_redis_default_accounts()"
    Context 'when all environment variables exist'
      setup() {
        echo "" > "$redis_real_conf"
        echo "" > "$redis_extra_conf"
        echo "" > "$redis_acl_file"
        export REDIS_REPL_PASSWORD="repl_password"
        export REDIS_SENTINEL_PASSWORD="sentinel_password"
        export REDIS_DEFAULT_PASSWORD="default_password"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_REPL_PASSWORD
        unset REDIS_SENTINEL_PASSWORD
        unset REDIS_DEFAULT_PASSWORD
      }
      After 'un_setup'

      It "builds default accounts correctly when all password envs are set"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "masteruser $REDIS_REPL_USER"
        The contents of file "$redis_real_conf" should include "masterauth $REDIS_REPL_PASSWORD"
        The contents of file "$redis_real_conf" should include "protected-mode yes"
        The contents of file "$redis_real_conf" should include "aclfile /data/users.acl"
        The contents of file "$redis_acl_file" should include "user $REDIS_REPL_USER on +psync +replconf +ping >$REDIS_REPL_PASSWORD"
        The contents of file "$redis_acl_file" should include "user $REDIS_SENTINEL_USER on allchannels +multi +slaveof +ping +exec +subscribe +config|rewrite +role +publish +info +client|setname +client|kill +script|kill >$REDIS_SENTINEL_PASSWORD"
        The contents of file "$redis_acl_file" should include "user default on >$REDIS_DEFAULT_PASSWORD ~* &* +@all"
      End
    End

    Context 'when default password environment variables exist'
      setup() {
        echo "" > "$redis_real_conf"
        echo "" > "$redis_extra_conf"
        echo "" > "$redis_acl_file"
        export REDIS_DEFAULT_PASSWORD="default_password"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After 'un_setup'

      It "builds default accounts correctly when only default password env is set"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "protected-mode yes"
        The contents of file "$redis_real_conf" should include "aclfile /data/users.acl"
        The contents of file "$redis_acl_file" should include "user default on >$REDIS_DEFAULT_PASSWORD ~* &* +@all"
      End
    End

    Context 'when all environment variables are not exist'
      setup() {
        echo "" > "$redis_real_conf"
        echo "" > "$redis_extra_conf"
        echo "" > "$redis_acl_file"
      }
      Before 'setup'

      It "disables protected mode when no password env is set"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "protected-mode no"
      End
    End
  End

  Describe "build_announce_ip_and_port()"
    It "builds announce ip and port correctly when advertised svc is enabled"
      redis_announce_host_value="172.0.0.1"
      redis_announce_port_value="31000"
      When call build_announce_ip_and_port
      The contents of file "$redis_real_conf" should include "replica-announce-port $redis_announce_port_value"
      The contents of file "$redis_real_conf" should include "replica-announce-ip $redis_announce_host_value"
      The stdout should include "redis use nodeport $redis_announce_host_value:$redis_announce_port_value to announce"
    End

    It "builds announce ip and port correctly when advertised svc is not enabled"
      unset redis_announce_host_value
      unset redis_announce_port_value
      export CURRENT_POD_NAME="redis-redis-0"
      export REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis.default.svc.cluster.local,redis-redis-1.redis-redis.default.svc.cluster.local"
      When call build_announce_ip_and_port
      The contents of file "$redis_real_conf" should include "replica-announce-ip redis-redis-0.redis-redis.default.svc.cluster.local"
      The stdout should include "redis use kb pod fqdn redis-redis-0.redis-redis.default.svc.cluster.local to announce"
    End

    It "exits with error when failed to get current pod fqdn"
      unset redis_announce_host_value
      unset redis_announce_port_value
      export CURRENT_POD_NAME="redis-redis-2"
      export REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis.default,redis-redis-1.redis-redis.default"
      When run build_announce_ip_and_port
      The status should be failure
      The stdout should include "Error: Failed to get current pod: redis-redis-2 fqdn from redis pod fqdn list: redis-redis-0.redis-redis.default,redis-redis-1.redis-redis.default. Exiting."
    End
  End

  Describe "build_redis_service_port()"
    It "builds redis service port correctly when SERVICE_PORT env is set"
      service_port="6380"
      When call build_redis_service_port
      The contents of file "$redis_real_conf" should include "port 6380"
    End
  End

  Describe "parse_redis_announce_addr()"
    It "parses redis advertised service correctly when matching svc is found"
      export REDIS_ADVERTISED_PORT="redis-redis-redis-advertised-0:31000,redis-redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.1"
      When call parse_redis_announce_addr "redis-redis-0"
      The variable redis_announce_port_value should eq "31000"
      The variable redis_announce_host_value should eq "10.0.0.1"
      The stdout should include "Found matching svcName and port for podName 'redis-redis-0'"
    End

    It "exits with error when no matching svc is found"
      export REDIS_ADVERTISED_PORT="redis-redis-redis-advertised-0:31000,redis-redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.2"
      When run parse_redis_announce_addr "redis-redis-2"
      The status should be failure
      The stdout should include "Error: No matching svcName and port found for podName 'redis-redis-2'"
    End

    It "ignores parsing when REDIS_ADVERTISED_PORT env is not set"
      unset REDIS_ADVERTISED_PORT
      When call parse_redis_announce_addr "redis-redis-0"
      The status should be success
      The stdout should include "Environment variable REDIS_ADVERTISED_PORT not found. Ignoring."
    End
  End

  Describe "check_current_pod_is_primary()"
    Context 'mapping with pod name'
      un_setup() {
        unset CURRENT_POD_NAME
        unset REDIS_COMPONENT_NAME
        unset primary
      }
      After 'un_setup'

      It "returns true when current pod name matches the primary"
        export CURRENT_POD_NAME="redis-redis-0"
        export REDIS_COMPONENT_NAME="redis-redis"
        primary="redis-redis-0.redis-redis-headless.default"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with name mapping"
      End

      It "returns false when current pod does not match the primary"
        export CURRENT_POD_NAME="redis-redis-1"
        export REDIS_COMPONENT_NAME="redis-redis"
        primary="redis-redis-0.redis-redis-headless.default"
        When call check_current_pod_is_primary
        The status should be failure
      End
    End

    Context 'mapping with pod ip and service port'
      setup() {
        export CURRENT_POD_NAME="redis-redis-0"
        export CURRENT_POD_IP="10.0.0.1"
        service_port="6379"
        primary="10.0.0.1"
        primary_port="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_POD_IP
        unset CURRENT_POD_NAME
        unset service_port
        unset primary
        unset primary_port
      }
      After 'un_setup'

      It "returns true when current pod IP and service port matches the primary"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with pod ip mapping"
      End
    End

    Context 'mapping with advertised svc host and port'
      setup() {
        export CURRENT_POD_NAME="redis-redis-0"
        export CURRENT_POD_IP="10.0.0.1"
        service_port="6379"
        redis_announce_host_value="172.0.0.1"
        redis_announce_port_value="31000"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_POD_IP
        unset service_port
        unset primary
        unset primary_port
        unset redis_announce_host_value
        unset redis_announce_port_value
      }
      After 'un_setup'

      It "returns false when current redis_announce_host_value and redis_announce_port_value exist but not match"
        primary="172.0.0.1"
        primary_port="32000"
        When call check_current_pod_is_primary
        The status should be failure
        The stdout should include "redis advertised svc host and port exist but not match"
      End

      It "returns true when current redis_announce_host_value and redis_announce_port_value matches the primary"
        primary="172.0.0.1"
        primary_port="31000"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with advertised svc mapping"
      End
    End
  End

  Describe "rebuild_redis_acl_file()"
    It "rebuilds redis acl file by removing specific user lines"
      echo "user default on >default_password" > "$redis_acl_file"
      echo "user repl_user on >repl_password" >> "$redis_acl_file"
      echo "user sentinel_user on >sentinel_password" >> "$redis_acl_file"
      export REDIS_REPL_USER="repl_user"
      export REDIS_SENTINEL_USER="sentinel_user"
      When call rebuild_redis_acl_file
      The status should be success
      The contents of file "$redis_acl_file" should not include "user default on"
      The contents of file "$redis_acl_file" should not include "user repl_user on"
      The contents of file "$redis_acl_file" should not include "user sentinel_user on"
    End

    It "creates an empty redis acl file if it does not exist"
      rm -f "$redis_acl_file"
      When call rebuild_redis_acl_file
      The path "$redis_acl_file" should be exist
      The contents of file "$redis_acl_file" should eq ""
    End
  End

  Describe "run_redis_cli()"
    timeout() {
      [[ $REDISCLI_AUTH == "$SENTINEL_PASSWORD" ]] || return 1
      echo "$*"
    }

    It "uses Sentinel auth only in the environment, with TLS"
      SENTINEL_PASSWORD='s $*'
      REDIS_CLI_TLS_CMD="--tls --insecure"
      When call run_redis_cli SENTINEL_PASSWORD s 26379 SENTINEL master custom
      The status should be success
      The stdout should eq "3 redis-cli --tls --insecure --raw --no-auth-warning -h s -p 26379 SENTINEL master custom"
    End
  End

  Describe "get_default_initialize_primary_node()"
    Context "when min lexicographical order pod fqdn exists"
      setup() {
        export REDIS_POD_NAME_LIST="redis-2,redis-1,redis-0"
        export REDIS_POD_FQDN_LIST="redis-2.redis-headless.default,redis-1.redis-headless.default,redis-0.redis-headless.default"
        service_port="6379"
      }
      Before "setup"

      un_setup() {
        unset REDIS_POD_NAME_LIST
        unset REDIS_POD_FQDN_LIST
        unset service_port
      }
      After "un_setup"

      It "gets the minimum lexicographical order pod name as default primary node"
        When call get_default_initialize_primary_node
        The variable primary should eq "redis-0.redis-headless.default"
        The variable primary_port should eq "6379"
        The stdout should include "get the minimum lexicographical order pod name: redis-0.redis-headless.default as default primary node"
      End
    End

    Context "when min lexicographical order pod fqdn does not exist"
      setup() {
        export REDIS_POD_NAME_LIST="redis-2,redis-1,redis-0"
        export REDIS_POD_FQDN_LIST="redis-2.redis-headless.default,redis-1.redis-headless.default"
        service_port="6379"
      }
      Before "setup"

      un_setup() {
        unset REDIS_POD_NAME_LIST
        unset REDIS_POD_FQDN_LIST
        unset service_port
      }
      After "un_setup"

      It "exits with error if failed to get min lexicographical order pod fqdn"
        When run get_default_initialize_primary_node
        The status should be failure
        The stdout should include "Error: Failed to get min lexicographical order pod: $CURRENT_POD_NAME fqdn from redis pod fqdn list: redis-2.redis-headless.default,redis-1.redis-headless.default. Exiting."
      End
    End
  End

  Describe "init_or_get_primary_from_redis_sentinel()"
    Context "when SENTINEL_COMPONENT_NAME is not set"
      setup() {
        primary=""
        primary_port=""
        unset SENTINEL_COMPONENT_NAME
      }
      Before "setup"

      It "gets default primary node if SENTINEL_COMPONENT_NAME is not set"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        get_default_initialize_primary_node() {
          # shellcheck disable=SC2034
          primary="fake-primary"
          # shellcheck disable=SC2034
          primary_port="fake-primary-port"
        }
        When call init_or_get_primary_from_redis_sentinel
        The status should be success
        The stdout should include "SENTINEL_COMPONENT_NAME env is not set, try to use default primary node"
        The variable primary should eq "fake-primary"
        The variable primary_port should eq "fake-primary-port"
      End
    End

    Context "when SENTINEL_POD_FQDN_LIST is not set"
      setup() {
        export SENTINEL_COMPONENT_NAME="redis-sentinel"
        unset SENTINEL_POD_FQDN_LIST
      }
      Before "setup"

      un_setup() {
        unset SENTINEL_COMPONENT_NAME
      }
      After "un_setup"

      It "exits with error if SENTINEL_POD_FQDN_LIST is not set"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        When run init_or_get_primary_from_redis_sentinel
        The status should be failure
        The stdout should include "Error: Required environment variable SENTINEL_POD_FQDN_LIST is not set."
      End
    End

    Context "Sentinel discovery"
      setup_discovery() {
        CURRENT_POD_NAME=db-0
        CURRENT_POD_IP=10.0.0.1
        REDIS_COMPONENT_NAME=db
        REDIS_POD_NAME_LIST=db-0,db-1
        REDIS_POD_FQDN_LIST=db-0.db-headless.ns,db-1.db-headless.ns
        SENTINEL_COMPONENT_NAME=sent
        SENTINEL_POD_FQDN_LIST=s0,s1,s2
        CUSTOM_SENTINEL_MASTER_NAME=custom
        sentinel_max_attempts=3
        round=1
        peer_role=slave
        peer_roles=()
        : > "$redis_real_conf"
      }
      Before 'setup_discovery'

      sleep_when_ut_mode_false() { round=$((round + 1)); }

      # Each row describes one poll. Repeat the last view until the attempt limit.
      run_redis_cli() {
        if [[ $1 == REDIS_DEFAULT_PASSWORD ]]; then
          # The local server has not started yet.
          [[ $2 != "$CURRENT_POD_NAME."* && "$3 $4 $5" == "6379 INFO replication" ]] || return 1
          local role="${peer_roles[round-1]:-$peer_role}"
          [[ $role != timeout ]] || return 124
          printf 'role:%s\r\n' "$role"
          return
        fi
        [[ "$1 $3 $4 $5 $6" == "SENTINEL_PASSWORD 26379 SENTINEL master custom" ]] || return 1
        local -a replies
        local address=$CURRENT_POD_IP port=6379 epoch=1 flags=master
        local failover_state=""
        read -ra replies <<< "${views[round-1]:-${views[-1]}}"
        case "${replies[${2#s}]}" in
          timeout) return 124 ;;
          empty) return 0 ;;
          auth) echo "NOAUTH private-detail"; return ;;
          wrong) echo "WRONGPASS private-detail"; return ;;
          absent) echo "ERR No such master with that name"; return ;;
          malformed) echo ip; return ;;
          bad_epoch) epoch=invalid ;;
          bad_port) port=invalid ;;
          initial) address=db-0.db-headless.ns; epoch=0 ;;
          new) address=db-1.db-headless.ns; epoch=2 ;;
          conflict) address=db-1.db-headless.ns; flags=master,s_down ;;
          self) ;;
          s_down) flags=master,s_down ;;
          old_s_down) epoch=0; flags=master,s_down ;;
          reconf_slaves) address=db-9.db-headless.ns; flags=master,s_down,failover_in_progress,force_failover; failover_state=reconf_slaves ;;
          update_config) address=db-9.db-headless.ns; flags=master,s_down,failover_in_progress,force_failover; failover_state=update_config ;;
          stale_reconf_slaves) flags=master,s_down,failover_in_progress,force_failover; failover_state=reconf_slaves ;;
          stale_update_config) flags=master,s_down,failover_in_progress,force_failover; failover_state=update_config ;;
          new_o_down) epoch=2; flags=master,s_down,o_down ;;
          select_slave) flags=master,s_down,failover_in_progress; failover_state=select_slave ;;
          o_down) flags=master,s_down,o_down ;;
          failover_in_progress|force_failover) flags="master,s_down,${replies[${2#s}]}" ;;
          *) return 1 ;;
        esac
        printf 'ip\n%s\nport\n%s\nflags\n%s\nconfig-epoch\n%s\n' "$address" "$port" "$flags" "$epoch"
        if [[ -n $failover_state ]]; then
          printf 'failover-state\n%s\n' "$failover_state"
        fi
      }

      It "accepts an empty component name as standalone"
        SENTINEL_COMPONENT_NAME=""
        When call init_or_get_primary_from_redis_sentinel
        The variable primary should eq db-0.db-headless.ns
        The stdout should include "default primary node"
      End

      It "rejects an empty Sentinel list"
        SENTINEL_POD_FQDN_LIST=""
        When run init_or_get_primary_from_redis_sentinel
        The status should eq 1
        The stdout should include "SENTINEL_POD_FQDN_LIST"
      End

      Context "following a new primary"
        Parameters
          "self new new" 1
          "self self self" 3
        End
        It "writes replicaof after $2 polls starting from $1"
          views=("$1" "new new failover_in_progress" "new new new")
          When call build_replicaof_config
          The status should be success
          The stdout should include "db-1.db-headless.ns"
          The variable round should eq "$2"
          The contents of file "$redis_real_conf" should eq "replicaof db-1.db-headless.ns 6379"
        End
      End

      Context "following a majority primary during decided failover states"
        Parameters
          reconf_slaves
          update_config
        End
        It "follows the majority primary while a minority Sentinel remains in $1"
          CURRENT_POD_NAME=db-2
          CURRENT_POD_IP=10.0.0.3
          views=("conflict conflict $1")
          When call build_replicaof_config
          The status should be success
          The variable round should eq 1
          The stdout should include "Following Sentinel primary db-1.db-headless.ns:6379."
          The contents of file "$redis_real_conf" should eq "replicaof db-1.db-headless.ns 6379"
        End
      End

      Context "safe startup"
        Parameters
          "absent absent timeout" 1 db-0.db-headless.ns
          "initial absent absent" 1 db-0.db-headless.ns
          "o_down o_down timeout" 3 10.0.0.1
          "o_down o_down absent" 3 10.0.0.1
          "o_down o_down reconf_slaves" 3 10.0.0.1
          "o_down o_down update_config" 3 10.0.0.1
          "s_down s_down timeout" 3 10.0.0.1
          "o_down o_down o_down" 3 10.0.0.1
        End
        It "accepts $1 after $2 polls"
          views=("$1")
          When call build_replicaof_config
          The status should be success
          The stdout should include "$3"
          The variable primary should eq "$3"
          The variable round should eq "$2"
          The contents of file "$redis_real_conf" should eq ""
        End
      End

      It "recovers the former primary at a higher epoch despite a lower-epoch decided failover"
        views=("stale_update_config new_o_down new_o_down" "new_o_down new_o_down stale_reconf_slaves" "stale_reconf_slaves new_o_down new_o_down")
        When call build_replicaof_config
        The status should be success
        The stdout should include "$CURRENT_POD_IP"
        The variable primary should eq "$CURRENT_POD_IP"
        The variable round should eq 3
        The contents of file "$redis_real_conf" should eq ""
      End

      It "refuses to initialize after observing a positive epoch in an earlier poll"
        views=("new absent absent" "timeout absent absent")
        peer_role=slave
        When run build_replicaof_config
        The status should eq 1
        The stdout should include "attempts=3 quorum=2 absent=2 max_epoch=-1 best_votes=0"
        The stdout should not include "default primary node"
        The contents of file "$redis_real_conf" should eq ""
      End

      It "refuses to initialize the default primary while a peer is master"
        views=("absent absent absent")
        peer_role=master
        When run build_replicaof_config
        The status should eq 1
        The stdout should include "still reports role:master"
        The stdout should include "attempts=3 quorum=2 absent=3"
        The contents of file "$redis_real_conf" should eq ""
      End

      It "refuses to initialize after an earlier poll saw an active peer master"
        views=("absent absent absent")
        peer_roles=(master)
        peer_role=timeout
        When run build_replicaof_config
        The status should eq 1
        The stdout should include "still reports role:master"
        The stdout should include "attempts=3 quorum=2 absent=3"
        The contents of file "$redis_real_conf" should eq ""
      End

      It "starts a replica immediately when the default primary is already running"
        CURRENT_POD_NAME=db-1
        CURRENT_POD_IP=10.0.0.2
        views=("absent absent absent")
        peer_role=master
        When call build_replicaof_config
        The status should be success
        The variable round should eq 1
        The stdout should not include "still reports role:master"
        The contents of file "$redis_real_conf" should eq "replicaof db-0.db-headless.ns 6379"
      End

      It "allows a single Sentinel to recover on stable subjective down"
        SENTINEL_POD_FQDN_LIST=s0
        views=("s_down")
        When call build_replicaof_config
        The status should be success
        The stdout should include "$CURRENT_POD_IP"
        The variable round should eq 3
        The contents of file "$redis_real_conf" should eq ""
      End

      Context "interrupted confirmation"
        Parameters
          "o_down o_down failover_in_progress"
          "o_down force_failover o_down"
          "o_down timeout timeout"
          "o_down o_down self"
        End
        It "requires three fresh polls after $1"
          sentinel_max_attempts=6
          down="o_down o_down o_down"
          views=("$down" "$down" "$1" "$down")
          When call build_replicaof_config
          The status should be success
          The variable round should eq 6
          The stdout should include "$CURRENT_POD_IP"
          The contents of file "$redis_real_conf" should eq ""
        End
      End

      Context "unsafe startup"
        Parameters
          "new timeout timeout" slave
          "timeout timeout timeout" slave
          "auth auth auth" slave
          "wrong wrong wrong" slave
          "empty empty empty" slave
          "malformed malformed malformed" slave
          "bad_epoch bad_port timeout" slave
          "self absent absent" slave
          "self self conflict" slave
          "o_down o_down conflict" slave
          "o_down o_down select_slave" slave
          "old_s_down old_s_down reconf_slaves" slave
          "old_s_down old_s_down update_config" slave
          "o_down o_down stale_reconf_slaves" slave
          "stale_update_config o_down o_down" slave
          "self self new" slave
          "self self self" slave
          "o_down o_down timeout" master
          "o_down o_down o_down" master
        End
        It "fails closed for $1 with peer role $2"
          views=("$1")
          peer_role=$2
          When run build_replicaof_config
          The status should eq 1
          The stdout should include "attempts=3 quorum=2 absent="
          The stdout should not include "private-detail"
          The stderr should eq ""
          The stdout should not include "default primary node"
          The contents of file "$redis_real_conf" should eq ""
        End
      End
    End
  End
End
