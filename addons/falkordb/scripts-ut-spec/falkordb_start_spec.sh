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

  Describe "Sentinel and peer clients"
    timeout() {
      [[ ${REDISCLI_AUTH-unset} == "$expected_auth" ]] || return 1
      echo "$*"
    }

    It "uses Sentinel auth only in the environment, with TLS"
      SENTINEL_PASSWORD='s $*'
      expected_auth="$SENTINEL_PASSWORD"
      REDIS_CLI_TLS_CMD="--tls --insecure"
      When call sentinel_cli s 26379 SENTINEL master custom
      The status should be success
      The stdout should eq "3 redis-cli --tls --insecure --raw --no-auth-warning -h s -p 26379 SENTINEL master custom"
    End

    It "does not start another CLI after the production deadline"
      ut_mode=false
      deadline=$SECONDS
      When call sentinel_cli s 26379 PING
      The status should eq 124
    End

    It "uses the data password for replication probes"
      REDIS_DEFAULT_PASSWORD=data
      SENTINEL_PASSWORD=other
      expected_auth=data
      When call data_peer_cli peer 6379 INFO replication
      The status should be success
      The stdout should eq "3 redis-cli --raw --no-auth-warning -h peer -p 6379 INFO replication"
    End

    It "clears inherited auth when no password is set"
      export REDISCLI_AUTH=inherited
      SENTINEL_PASSWORD=""
      expected_auth="unset"
      When call sentinel_cli s 26379 PING
      The status should be success
      The stdout should eq "3 redis-cli --raw --no-auth-warning -h s -p 26379 PING"
    End
  End

  Describe "query_sentinel_master_info()"
    It "preserves field positions across empty values and handles CRLF and optional defaults"
      sentinel_cli() {
        printf 'runid\r\n\r\nip\r\n[fd00::1]\r\nport\r\n6380\r\nflags\r\nmaster\r\nconfig-epoch\r\n8\r\nfailover-timeout\r\ninvalid\r\n'
      }
      When call query_sentinel_master_info s 26379 db
      The status should be success
      The stdout should eq "monitored|fd00::1|6380|master|8|5000|60000"
    End

    It "does not treat a failed CLI as explicit absence"
      sentinel_cli() { echo "ERR No such master"; return 124; }
      When call query_sentinel_master_info s 26379 db
      The status should be failure
    End
  End

  Describe "primary address boundaries"
    It "preserves IPv6 in a load balancer service mapping"
      REDIS_LB_ADVERTISED_HOST="svc-0:10.0.0.1,svc-1:fd00:1::2"
      When call extract_lb_host_by_svc_name svc-1
      The stdout should eq "fd00:1::2"
    End

    It "matches a bracketed advertised IPv6 address"
      redis_announce_host_value="[FD00::A]"
      redis_announce_port_value=6379
      primary=fd00::a
      When call check_current_pod_is_primary
      The status should be success
      The stdout should include "advertised svc mapping"
    End

    Context "invalid identity"
      Parameters
        # shellcheck disable=SC2286
        '' '' 10.0.0.1
        # shellcheck disable=SC2286
        '' db other.db
        pod '' pod.other
        pod db pod.db-other
        pod db otherpod.db
        pod db ''
      End
      It "rejects $3 for pod '$1' and component '$2'"
        CURRENT_POD_NAME=$1
        REDIS_COMPONENT_NAME=$2
        CURRENT_POD_IP=""
        primary=$3
        When call check_current_pod_is_primary
        The status should be failure
      End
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
        CURRENT_POD_IP="[FD00::A]"
        REDIS_COMPONENT_NAME=db
        REDIS_POD_NAME_LIST=db-1,db-0
        REDIS_POD_FQDN_LIST=db-1.db-headless.ns,db-0.db-headless.ns
        SENTINEL_COMPONENT_NAME=sent
        SENTINEL_POD_FQDN_LIST=s0,s1,s2
        CUSTOM_SENTINEL_MASTER_NAME=custom
        SENTINEL_SELF_CONFIRM_POLLS=2
        sentinel_max_attempts=3
        round=1
        peer_role=slave
        : > "$redis_real_conf"
      }
      Before 'setup_discovery'

      sleep_when_ut_mode_false() { round=$((round + 1)); }

      discovery_cli() {
        local peer=db-1
        if [[ $CURRENT_POD_NAME == db-1 ]]; then peer=db-0; fi
        [[ "$*" == "REDIS_DEFAULT_PASSWORD $peer.db-headless.ns 6379 INFO replication" ]] || { echo role:master; return; }
        printf 'role:%s\r\n' "$peer_role"
      }

      # Each row describes one poll. Repeat the last view until the deadline.
      sentinel_cli() {
        [[ "$2 $3 $4 $5" == "26379 SENTINEL master custom" ]] || return 1
        local -a replies
        local address=${reported_host:-fd00::a} port=${reported_port:-6379} epoch=1 flags=master
        read -ra replies <<< "${views[round-1]:-${views[-1]}}"
        case "${replies[${1#s}]}" in
          timeout) return 124 ;;
          empty) return 0 ;;
          auth) echo "NOAUTH private-detail"; return ;;
          wrong) echo "WRONGPASS private-detail"; return ;;
          error) echo "ERR private-detail"; return ;;
          absent) printf 'ERR No such master with that name\r\n'; return ;;
          malformed) echo ip; return ;;
          bad_epoch) epoch=invalid ;;
          initial) address=db-0.db-headless.ns; epoch=0 ;;
          fixed) epoch=0 ;;
          other) address=db-1.db-headless.ns; epoch=0 ;;
          new) address="[FD00::B]"; epoch=2 ;;
          new_ip) address=fd00::b; epoch=2 ;;
          new_lb) address=fd00:3::6; port=6379; epoch=2 ;;
          conflict) address=db-1.db-headless.ns ;;
          self) ;;
          *) flags="master,${replies[${1#s}]}" ;;
        esac
        printf 'ip\n%s\nport\n%s\nflags\n%s\nconfig-epoch\n%s\n' "$address" "$port" "$flags" "$epoch"
      }

      Context "IPv6 LB startup with a host endpoint registered by postProvision"
        setup_lb() {
          REDIS_LB_ADVERTISED_HOST="db-0:fd00:3::5,db-1:fd00:3::6"
          REDIS_ADVERTISED_PORT="db-0:31080,db-1:31081"
          CURRENT_POD_HOST_IP=fd00:2::9
          reported_host=fd00:2::9
          reported_port=31080
        }
        Before 'setup_lb'

        start_lb() {
          parse_redis_announce_addr "$CURRENT_POD_NAME"
          build_announce_ip_and_port
          build_replicaof_config
        }

        Context "original primary"
          Parameters
            "o_down o_down o_down" "Confirmed cold primary"
            "fixed absent absent" "Resuming partial Sentinel registration"
          End
          It "recovers after three polls of $1 and announces only the LB"
            views=("$1")
            When call start_lb
            The status should be success
            The variable round should eq 3
            The stdout should include "$2"
            The contents of file "$redis_real_conf" should eq "replica-announce-port 6379
replica-announce-ip fd00:3::5"
          End
        End

        It "waits on a fast restart and follows the newly elected LB"
          views=("self self self" "new_lb new_lb new_lb")
          When call start_lb
          The status should be success
          The variable round should eq 2
          The stdout should include "Sentinel majority selected fd00:3::6"
          The contents of file "$redis_real_conf" should eq "replica-announce-port 6379
replica-announce-ip fd00:3::5
replicaof fd00:3::6 6379"
        End

        Context "legacy port ownership"
          Parameters
            db-0 "db-0:6379,db-1:6379" 6379
            db-1 "db-0:31080,db-1:31081" 31081
          End
          It "recognizes $1 on port $3"
            CURRENT_POD_NAME=$1
            REDIS_ADVERTISED_PORT=$2
            reported_port=$3
            views=("self self self")
            When call start_lb
            The status should be success
            The variable round should eq 2
            The stdout should include "Confirmed healthy primary"
            The contents of file "$redis_real_conf" should not include "replicaof"
          End
        End

        It "drops the legacy endpoint when reparsing an IPv4 LB"
          parse_redis_announce_addr "$CURRENT_POD_NAME" >/dev/null
          REDIS_LB_ADVERTISED_HOST="db-0:10.0.0.5"
          views=("self self self")
          When call start_lb
          The status should be success
          The variable round should eq 1
          The stdout should include "Sentinel majority selected"
          The contents of file "$redis_real_conf" should include "replicaof fd00:2::9 31080"
        End

        Context "another pod's endpoint"
          Parameters
            db-1 "db-0:31080,db-1:31081" fd00:2::9 31080
            db-1 "db-0:6379,db-1:6379" fd00:2::9 6379
            db-0 "db-0:31080,db-1:31081" fd00:9::9 31080
          End
          It "starts $1 as a replica of $3 port $4"
            CURRENT_POD_NAME=$1
            REDIS_ADVERTISED_PORT=$2
            reported_host=$3
            reported_port=$4
            views=("self self self")
            When call start_lb
            The status should be success
            The variable round should eq 1
            The stdout should include "Sentinel majority selected"
            The contents of file "$redis_real_conf" should include "replicaof $3 $4"
          End
        End

        It "refuses partial registration on a co-located replica"
          CURRENT_POD_NAME=db-1
          views=("fixed absent absent")
          When run start_lb
          The status should eq 1
          The stdout should include "attempts=3"
          The contents of file "$redis_real_conf" should not include "replicaof"
        End
      End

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

      It "writes an unbracketed IPv6 replicaof on a 2/3 majority"
        views=("new new_ip timeout")
        When call build_replicaof_config
        The status should be success
        The stdout should include "fd00::b"
        The variable round should eq 1
        The contents of file "$redis_real_conf" should eq "replicaof fd00::b 6379"
      End

      It "waits across SDOWN even if the first view looks healthy"
        views=("self self self" "s_down,o_down,failover_in_progress self self" "new new new")
        When call build_replicaof_config
        The status should be success
        The stdout should include "fd00::b"
        The variable round should eq 3
        The contents of file "$redis_real_conf" should eq "replicaof fd00::b 6379"
      End

      Context "transitional views"
        Parameters
          "s_down self self"
          "o_down self self"
          "disconnected self self"
          "new new failover_in_progress"
          "new new force_failover"
          "self self new"
          "self self conflict"
        End
        It "waits out $1 before following the new primary"
          SENTINEL_SELF_CONFIRM_POLLS=1
          views=("$1" "new new new")
          When call build_replicaof_config
          The status should be success
          The variable round should eq 2
          The stdout should include "fd00::b"
          The contents of file "$redis_real_conf" should eq "replicaof fd00::b 6379"
        End
      End

      Context "safe startup"
        Parameters
          "absent absent timeout" 1 db-0.db-headless.ns 3
          "initial absent absent" 3 db-0.db-headless.ns 3
          "fixed absent timeout" 3 db-0.db-headless.ns 3
          "self self self" 2 fd00::a 3
          "o_down o_down o_down" 3 fd00::a 3
          "s_down s_down s_down" 3 fd00::a 1
        End
        It "accepts $1 after $2 polls"
          views=("$1")
          COMPONENT_REPLICAS=$4
          When call build_replicaof_config
          The status should be success
          The stdout should include "$3"
          The variable primary should eq "$3"
          The variable round should eq "$2"
          The contents of file "$redis_real_conf" should eq ""
        End
      End

      Context "unsafe startup"
        Parameters
          "new timeout timeout" slave
          "timeout timeout timeout" slave
          "auth auth auth" slave
          "wrong error empty" slave
          "empty empty empty" slave
          "malformed bad_epoch timeout" slave
          "self absent timeout" slave
          "other absent timeout" slave
          "initial absent absent" master
          "self self conflict" slave
          "self self new" slave
          "self self self" master
          "o_down o_down timeout" slave
          "o_down o_down o_down" master
          "s_down s_down s_down" slave
          "failover_in_progress self self" slave
        End
        It "fails closed for $1 with peer role $2"
          views=("$1")
          peer_role=$2
          When run build_replicaof_config
          The status should eq 1
          The stdout should include "attempts=3"
          The stdout should not include "private-detail"
          The stdout should not include "default primary node"
          The contents of file "$redis_real_conf" should eq ""
        End
      End

      It "requires a full time window in production even if the poll threshold is met"
        ut_mode=false
        views=("self self self")
        When run build_replicaof_config
        The status should eq 1
        The stdout should include "attempts=3"
      End

      It "allows a single Sentinel to recover on stable subjective down"
        SENTINEL_POD_FQDN_LIST=s0
        views=("s_down")
        When call build_replicaof_config
        The status should be success
        The stdout should include "Confirmed cold primary"
        The variable round should eq 3
      End

      It "resets confirmation after an interrupted healthy view"
        views=("self self self" "timeout timeout timeout" "self self self")
        When run build_replicaof_config
        The status should eq 1
        The stdout should include "attempts=3"
      End
    End
  End

  Describe "build_replicaof_config guards"
    It "exits on discovery failure even without errexit"
      init_or_get_primary_from_redis_sentinel() { primary=stale; return 1; }
      When run build_replicaof_config
      The status should eq 1
    End

    It "exits on an empty primary"
      init_or_get_primary_from_redis_sentinel() { primary=""; }
      When run build_replicaof_config
      The status should eq 1
    End
  End
End
