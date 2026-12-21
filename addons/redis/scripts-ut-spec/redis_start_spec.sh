# shellcheck shell=bash
# shellcheck disable=SC2034

# we need bash 4 or higher to run this script in some cases
should_skip_when_shell_type_and_version_invalid() {
  # validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
  if validate_shell_type_and_version "bash" 4 &>/dev/null; then
    # should not skip
    return 1
  fi
  echo "redis_start_spec.sh skip case because dependency bash version 4 or higher is not installed."
  return 0
}

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Start Bash Script Tests"
  # load the scripts to be tested and dependencies
  Include ../scripts/redis-start.sh
  Include $common_library_file

  init() {
    # override name of redis related file defined in redis-start.sh because default conf /etc/redis/redis.conf does not exist
    redis_real_conf="./redis.conf"
    redis_acl_file="./users.acl"
    redis_acl_file_bak="./users.acl.bak"
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $redis_real_conf;
    rm -f $redis_acl_file;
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
    It "appends include directive to redis.conf"
      When call load_redis_template_conf
      The contents of file "$redis_real_conf" should include "include /etc/conf/redis.conf"
    End
  End

  Describe "build_redis_conf()"
    Context "when redis.conf already contains stale loadmodule from CONFIG REWRITE"
      setup() {
        # Simulate a redis.conf that was written by CONFIG REWRITE after a prior run.
        # This reproduces the CrashLoopBackOff trigger: emptyDir survives container
        # restart, so the file is not empty when the script runs again.
        # See: https://github.com/apecloud/kubeblocks-addons/issues/2686
        echo "loadmodule /opt/redis-stack/lib/redisearch.so" > "$redis_real_conf"
        echo "loadmodule /opt/redis-stack/lib/redistimeseries.so" >> "$redis_real_conf"
        echo "" > "$redis_acl_file"
        redis_template_conf="/etc/conf/redis.conf"
        load_redis_template_conf() {
          echo "include $redis_template_conf" >> "$redis_real_conf"
        }
        build_announce_ip_and_port() { :; }
        build_redis_service_port() { :; }
        build_redis_tls_config() { :; }
        build_replicaof_config() { :; }
        rebuild_redis_acl_file() { :; }
        build_redis_default_accounts() { :; }
      }
      Before "setup"

      un_setup() {
        rm -f "$redis_real_conf"
      }
      After "un_setup"

      It "truncates stale loadmodule lines before building new config"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        When call build_redis_conf
        The status should be success
        The contents of file "$redis_real_conf" should not include "loadmodule /opt/redis-stack/lib/redisearch.so"
        The contents of file "$redis_real_conf" should not include "loadmodule /opt/redis-stack/lib/redistimeseries.so"
        The contents of file "$redis_real_conf" should include "include $redis_template_conf"
      End
    End
  End

  Describe "build_redis_default_accounts()"
    Context 'when all environment variables exist'
      setup() {
        echo "" > $redis_real_conf
        echo "" > $redis_acl_file
        export REDIS_REPL_PASSWORD="repl_password"
        export REDIS_SENTINEL_PASSWORD="sentinel_password"
        export REDIS_DEFAULT_PASSWORD="default_password"
        export SERVICE_VERSION="7.2.4"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_REPL_PASSWORD
        unset REDIS_SENTINEL_PASSWORD
        unset REDIS_DEFAULT_PASSWORD
        unset SERVICE_VERSION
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
        redis_repl_sha256=$(echo -n "$REDIS_REPL_PASSWORD" | sha256sum | cut -d' ' -f1)
        redis_password_sha256=$(echo -n "$REDIS_DEFAULT_PASSWORD" | sha256sum | cut -d' ' -f1)
        redis_sentinel_password_sha256=$(echo -n "$REDIS_SENTINEL_PASSWORD" | sha256sum | cut -d' ' -f1)
        The contents of file "$redis_acl_file" should include "user $REDIS_REPL_USER on +psync +replconf +ping #$redis_repl_sha256"
        The contents of file "$redis_acl_file" should include "user $REDIS_SENTINEL_USER on allchannels +multi +slaveof +ping +exec +subscribe +config|rewrite +role +publish +info +client|setname +client|kill +script|kill #$redis_sentinel_password_sha256"
        The contents of file "$redis_acl_file" should include "user default on #$redis_password_sha256 ~* &* +@all"
      End
    End

    Context 'on redis 6.0'
      setup() {
        echo "" > $redis_real_conf
        echo "" > $redis_acl_file
        export REDIS_REPL_PASSWORD="repl_password"
        export REDIS_SENTINEL_PASSWORD="sentinel_password"
        export REDIS_DEFAULT_PASSWORD="default_password"
        export SERVICE_VERSION="6.0.20"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_REPL_PASSWORD
        unset REDIS_SENTINEL_PASSWORD
        unset REDIS_DEFAULT_PASSWORD
        unset SERVICE_VERSION
      }
      After 'un_setup'

      It "builds default accounts on redis 6.0 (skip allchannels and &*)"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        redis_repl_sha256=$(echo -n "$REDIS_REPL_PASSWORD" | sha256sum | cut -d' ' -f1)
        redis_password_sha256=$(echo -n "$REDIS_DEFAULT_PASSWORD" | sha256sum | cut -d' ' -f1)
        redis_sentinel_password_sha256=$(echo -n "$REDIS_SENTINEL_PASSWORD" | sha256sum | cut -d' ' -f1)
        The contents of file "$redis_acl_file" should include "user $REDIS_SENTINEL_USER on +multi +slaveof +ping +exec +subscribe +config|rewrite +role +publish +info +client|setname +client|kill +script|kill #$redis_sentinel_password_sha256"
        The contents of file "$redis_acl_file" should include "user default on #$redis_password_sha256 ~* +@all"
        The contents of file "$redis_acl_file" should not include "allchannels"
        The contents of file "$redis_acl_file" should not include "&*"
      End
    End

    Context 'when default password environment variables exist'
      setup() {
        echo "" > $redis_real_conf
        echo "" > $redis_acl_file
        export REDIS_DEFAULT_PASSWORD="default_password"
        export SERVICE_VERSION="7.2.4"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
        unset SERVICE_VERSION
      }
      After 'un_setup'

      It "builds default accounts correctly when only default password env is set"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "protected-mode yes"
        The contents of file "$redis_real_conf" should include "aclfile /data/users.acl"
        redis_password_sha256=$(echo -n "$REDIS_DEFAULT_PASSWORD" | sha256sum | cut -d' ' -f1)
        The contents of file "$redis_acl_file" should include "user default on #$redis_password_sha256 ~* &* +@all"
      End
    End

    Context 'when all environment variables are not exist'
      setup() {
        echo "" > $redis_real_conf
        echo "" > $redis_acl_file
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
    setup_announce() {
      : > "$redis_real_conf"
      unset redis_announce_host_value redis_announce_port_value FIXED_POD_IP_ENABLED
      SERVICE_VERSION=6.0.20
      SENTINEL_COMPONENT_NAME=redis-sentinel
      CURRENT_POD_NAME=redis-0
      CURRENT_POD_IP=10.0.0.3
      REDIS_POD_FQDN_LIST=redis-0.redis-headless.test.svc
    }
    Before 'setup_announce'

    It "builds announce ip and port correctly when advertised svc is enabled"
      redis_announce_host_value="172.0.0.1"
      redis_announce_port_value="31000"
      When call build_announce_ip_and_port
      The contents of file "$redis_real_conf" should include "replica-announce-port $redis_announce_port_value"
      The contents of file "$redis_real_conf" should include "replica-announce-ip $redis_announce_host_value"
      The stdout should include "redis use nodeport $redis_announce_host_value:$redis_announce_port_value to announce"
    End

    It "keeps the fixed Pod IP branch on Redis 6.0 with Sentinel"
      FIXED_POD_IP_ENABLED=true
      unset REDIS_POD_FQDN_LIST
      # Redirect the fixed-IP branch's absolute paths away from the host filesystem.
      source <(declare -f build_announce_ip_and_port | sed 's|/data/\.fixed_pod_ip_enabled|/dev/null|; s|/etc/redis/redis\.conf|"$redis_real_conf"|')
      When call build_announce_ip_and_port
      The status should be success
      The stdout should include "redis use immutable pod ip $CURRENT_POD_IP to announce"
      The contents of file "$redis_real_conf" should eq "replica-announce-ip $CURRENT_POD_IP"
    End

    It "announces the dynamic Pod IP on Redis 6.0 with Sentinel"
      When call build_announce_ip_and_port
      The status should be success
      The stdout should include "$CURRENT_POD_IP"
      The contents of file "$redis_real_conf" should eq "replica-announce-ip $CURRENT_POD_IP"
    End

    It "keeps the FQDN on Redis 6.0 without Sentinel"
      unset SENTINEL_COMPONENT_NAME
      When call build_announce_ip_and_port
      The status should be success
      The stdout should include "redis use kb pod fqdn $REDIS_POD_FQDN_LIST to announce"
      The contents of file "$redis_real_conf" should eq "replica-announce-ip $REDIS_POD_FQDN_LIST"
    End

    It "keeps the FQDN on Redis 7.2 with Sentinel"
      SERVICE_VERSION=7.2.4
      export CURRENT_POD_NAME="redis-redis-0"
      export REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis.default.svc.cluster.local,redis-redis-1.redis-redis.default.svc.cluster.local"
      When call build_announce_ip_and_port
      The status should be success
      The contents of file "$redis_real_conf" should eq "replica-announce-ip redis-redis-0.redis-redis.default.svc.cluster.local"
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
      export service_port="6380"
      When call build_redis_service_port
      The contents of file "$redis_real_conf" should include "port $SERVICE_PORT"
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

  Describe "build_replicaof_config()"
    setup_replicaof() {
      : > "$redis_real_conf"
      calls=$(mktemp)
      service_port=6379
      CURRENT_POD_NAME=redis-0
      CURRENT_POD_IP=10.0.0.3
      REDIS_COMPONENT_NAME=redis
      REDIS_DEFAULT_PASSWORD=test_pass
      unset redis_announce_host_value redis_announce_port_value FIXED_POD_IP_ENABLED REDIS_CLI_TLS_CMD
      reported_host=10.0.0.1
      reported_port=6379
      query_seconds=0
      SECONDS=0
    }
    Before 'setup_replicaof'
    After 'rm -f "$calls"'

    sleep() {
      echo "sleep $1" >> "$calls"
      SECONDS=$((SECONDS + $1))
    }

    timeout() {
      echo "timeout $*" >> "$calls"
      shift
      "$@"
    }

    redis-cli() {
      case " $* " in
        *' -h 10.0.0.1 '*)
          case "$old_primary" in
            timeout) printf 'role:master\r\n'; return 124 ;;
            slave) printf '# Replication\r\nrole:slave\r\n' ;;
            *) return 1 ;;
          esac ;;
        *' -h 10.0.0.2 '*|*' -h fd00::5 '*) printf '# Replication\r\nrole:master\r\nconnected_slaves:0\r\n' ;;
        *) return 1 ;;
      esac
    }

    Context "Sentinel responses during startup"
      init_or_get_primary_from_redis_sentinel() {
        echo query >> "$calls"
        SECONDS=$((SECONDS + query_seconds))
        if [[ $reported_host == fallback ]]; then
          get_default_initialize_primary_node
          return
        fi
        primary=$reported_host
        primary_port=$reported_port
        reported_host=${next_host:-$reported_host}
      }

      It "probes the primary once before following its IP"
        reported_host=10.0.0.2
        When run build_replicaof_config
        The status should be success
        The contents of file "$calls" should eq "query
timeout 5 redis-cli -h 10.0.0.2 -p 6379 -a test_pass INFO replication"
        The contents of file "$redis_real_conf" should eq "replicaof 10.0.0.2 6379"
      End

      It "passes TLS arguments and omits authentication without a password"
        reported_host=10.0.0.2
        REDIS_CLI_TLS_CMD="--tls --insecure"
        unset REDIS_DEFAULT_PASSWORD
        When run build_replicaof_config
        The status should be success
        The contents of file "$calls" should include "timeout 5 redis-cli --tls --insecure -h 10.0.0.2 -p 6379 INFO replication"
        The contents of file "$calls" should not include " -a "
        The contents of file "$redis_real_conf" should eq "replicaof 10.0.0.2 6379"
      End

      Context "failover"
        Parameters
          unreachable
          timeout
          slave
        End
        It "waits for a new master when the old IP reports $1"
          old_primary=$1
          next_host=10.0.0.2
          When run build_replicaof_config
          The status should be success
          The stdout should include "waiting for Sentinel failover"
          The contents of file "$calls" should include "-h 10.0.0.1 -p 6379 -a test_pass INFO replication
sleep 5
query
timeout 5 redis-cli -h 10.0.0.2 -p 6379 -a test_pass INFO replication"
          The contents of file "$redis_real_conf" should eq "replicaof 10.0.0.2 6379"
        End
      End

      It "refuses to start if the primary stays unreachable"
        primary_wait_timeout_seconds=10
        When run build_replicaof_config
        The status should eq 1
        The stderr should include "not a reachable master"
        The stdout should include "waiting for Sentinel failover"
        The contents of file "$redis_real_conf" should not include "replicaof"
      End

      It "counts Sentinel query time against the 180 second deadline"
        query_seconds=60
        When run build_replicaof_config
        The status should eq 1
        The stderr should include "not a reachable master"
        The stdout should include "waiting for Sentinel failover"
        The value "$(grep -c '^query$' "$calls")" should eq 3
        The contents of file "$redis_real_conf" should not include "replicaof"
      End

      Context "fallback to the default primary while waiting"
        Parameters
          redis-1
          redis-0
        End
        It "rejects the fallback FQDN even when running on $1"
          CURRENT_POD_NAME=$1
          REDIS_POD_NAME_LIST=redis-1,redis-0
          REDIS_POD_FQDN_LIST=redis-1.redis-headless.test.svc,redis-0.redis-headless.test.svc
          next_host=fallback
          primary_wait_timeout_seconds=10
          When run build_replicaof_config
          The status should eq 1
          The stderr should include "not a reachable master"
          The stdout should include "ignoring non-numeric primary redis-0.redis-headless.test.svc"
          The stdout should not include "current pod is primary"
          The contents of file "$redis_real_conf" should not include "replicaof"
        End
      End

      It "starts as primary when Sentinel switches to this Pod IP"
        next_host=$CURRENT_POD_IP
        When run build_replicaof_config
        The status should be success
        The stdout should include "current pod is primary with pod ip mapping"
        The contents of file "$calls" should include "sleep 5"
        The contents of file "$calls" should not include "-h $CURRENT_POD_IP"
        The contents of file "$redis_real_conf" should not include "replicaof"
      End

      Context "stable addresses"
        Parameters
          nodeport
          fixed
        End
        It "follows a $1 address without a probe"
          if [[ $1 == nodeport ]]; then
            redis_announce_host_value=10.0.0.4
            redis_announce_port_value=31001
            reported_port=31000
          else
            FIXED_POD_IP_ENABLED=true
          fi
          When run build_replicaof_config
          The status should be success
          The stdout should not include "waiting for Sentinel failover"
          The contents of file "$calls" should eq "query"
          The contents of file "$redis_real_conf" should eq "replicaof 10.0.0.1 $reported_port"
        End
      End

      Context "the current Pod is already primary"
        Parameters
          redis-0.redis-headless.test.svc 6379
          10.0.0.3 6379
          10.0.0.4 31000
        End
        It "accepts its own address $1 without a probe or replicaof"
          reported_host=$1
          reported_port=$2
          if [[ $2 == 31000 ]]; then
            redis_announce_host_value=$1
            redis_announce_port_value=$2
          fi
          When run build_replicaof_config
          The status should be success
          The stdout should include "current pod is primary"
          The contents of file "$calls" should eq "query"
          The contents of file "$redis_real_conf" should not include "replicaof"
        End
      End
    End

    Context "Sentinel vote parsing"
      Parameters
        fd00::5
        10.0.0.2
        redis-1.redis-headless.test.svc
      End
      It "preserves the host and port for $1 and only probes numeric addresses"
        Skip if "Bash 4 or later required" should_skip_when_shell_type_and_version_invalid
        SENTINEL_COMPONENT_NAME=redis-sentinel
        SENTINEL_POD_FQDN_LIST=sentinel-0.headless.test.svc
        voted_host=$1
        retry_get_master_addr_by_name_from_sentinel() {
          REDIS_SENTINEL_PRIMARY_INFO=("$voted_host" 6379)
        }
        When call build_replicaof_config
        The status should be success
        The variable primary should eq "$voted_host"
        The variable primary_port should eq 6379
        The stdout should include "has master info"
        The contents of file "$redis_real_conf" should eq "replicaof $voted_host 6379"
        if [[ $voted_host == redis-* ]]; then
          The contents of file "$calls" should not include "INFO replication"
        else
          The contents of file "$calls" should include "-h $voted_host -p 6379 -a test_pass INFO replication"
        fi
      End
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
      echo "user default on >default_password" > $redis_acl_file
      echo "user repl_user on >repl_password" >> $redis_acl_file
      echo "user sentinel_user on >sentinel_password" >> $redis_acl_file
      export REDIS_REPL_USER="repl_user"
      export REDIS_SENTINEL_USER="sentinel_user"
      When call rebuild_redis_acl_file
      The status should be success
      The contents of file "$redis_acl_file" should not include "user default on"
      The contents of file "$redis_acl_file" should not include "user repl_user on"
      The contents of file "$redis_acl_file" should not include "user sentinel_user on"
    End

    It "creates an empty redis acl file if it does not exist"
      rm -f $redis_acl_file
      When call rebuild_redis_acl_file
      The path "$redis_acl_file" should be exist
      The contents of file "$redis_acl_file" should eq ""
    End
  End

  Describe "build_sentinel_get_master_addr_by_name_command()"
    It "builds sentinel get-master-addr-by-name command correctly"
      export REDIS_COMPONENT_NAME="redis-redis"
      export SENTINEL_SERVICE_PORT="26379"
      When call build_sentinel_get_master_addr_by_name_command "sentinel1.redis-sentinel-headless"
      The output should eq "timeout 5 redis-cli  -h sentinel1.redis-sentinel-headless -p 26379 sentinel get-master-addr-by-name redis-redis"
    End

    It "builds sentinel get-master-addr-by-name command correctly"
      export REDIS_COMPONENT_NAME="redis-redis"
      export SENTINEL_SERVICE_PORT="26379"
      export SENTINEL_PASSWORD="sentinel_password"
      When call build_sentinel_get_master_addr_by_name_command "sentinel1.redis-sentinel-headless"
      The output should eq "timeout 5 redis-cli  -h sentinel1.redis-sentinel-headless -p 26379 -a sentinel_password sentinel get-master-addr-by-name redis-redis"
    End
  End

  Describe "get_master_addr_by_name_from_sentinel()"
    It "handles empty sentinel password"
      unset SENTINEL_PASSWORD
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo $SENTINEL_PASSWORD 1111"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Empty primary info retrieved from sentinel"
      The stdout should include "execute get-master-addr-by-name command: echo  1111"
    End

    It "handles not empty sentinel password"
      SENTINEL_PASSWORD="sentinel_password"
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo $SENTINEL_PASSWORD"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Empty primary info retrieved from sentinel"
      The stdout should include "execute get-master-addr-by-name command: echo ********"
    End

    It "retrieves primary info from sentinel successfully"
      # Mock the command to get redis master addr info from sentinel
      build_sentinel_get_master_addr_by_name_command() {
        mock_output="172.18.0.3 31081"
        # shellcheck disable=SC2028
        echo "echo '$mock_output'"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be success
      The stdout should include "Successfully retrieved primary info from sentinel"
    End

    It "handles empty primary info from sentinel"
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo ''"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Empty primary info retrieved from sentinel"
    End

    It "retries on timeout error from sentinel"
      build_sentinel_get_master_addr_by_name_command() {
        echo "return 124"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Timeout occurred while retrieving primary info from sentinel. Retrying..."
    End

    It "retries on other errors from sentinel"
      build_sentinel_get_master_addr_by_name_command() {
        echo "return 1"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Error occurred while retrieving primary info from sentinel. Retrying..."
    End
  End

  Describe "retry_get_master_addr_by_name_from_sentinel()"
    It "retries to get primary info from sentinel successfully"
      get_master_addr_by_name_from_sentinel() {
        # mock get_master_addr_by_name_from_sentinel success
        return 0
      }
      When call retry_get_master_addr_by_name_from_sentinel 2 1 "sentinel1.redis-sentinel-headless"
      The status should be success
    End

    It "retries to get primary info from sentinel and fails"
      get_master_addr_by_name_from_sentinel() {
        # mock get_master_addr_by_name_from_sentinel failure
        return 1
      }
      When call retry_get_master_addr_by_name_from_sentinel 1 1 "sentinel1.redis-sentinel-headless"
      The status should be failure
      The stdout should include "Failed to retrieve primary info from sentinel"
      The stderr should include "Function 'get_master_addr_by_name_from_sentinel' failed after 1 retries"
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

    Context "when primary info is retrieved from sentinels"
      setup() {
        export SENTINEL_COMPONENT_NAME="redis-sentinel"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.redis-sentinel-headless,sentinel-1.redis-sentinel-headless,sentinel-2.redis-sentinel-headless"
      }
      Before "setup"

      un_setup() {
        unset SENTINEL_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
      }
      After "un_setup"

      It "retrieves primary info from multiple sentinels and selects the one with max count"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        build_sentinel_get_master_addr_by_name_command() {
          mock_output="172.18.0.3 31081"
          # shellcheck disable=SC2028
          echo "echo '$mock_output'"
        }
        When call init_or_get_primary_from_redis_sentinel
        The status should be success
        The variable primary should eq "172.18.0.3"
        The variable primary_port should eq "31081"
        The stdout should include "sentinel:sentinel-0.redis-sentinel-headless has master info: 172.18.0.3 31081"
        The stdout should include "sentinel:sentinel-1.redis-sentinel-headless has master info: 172.18.0.3 31081"
        The stdout should include "sentinel:sentinel-2.redis-sentinel-headless has master info: 172.18.0.3 31081"
      End
    End

    Context "when empty primary info is retrieved from sentinels"
      setup() {
        # shellcheck disable=SC2034
        retry_times=1
        # shellcheck disable=SC2034
        retry_delay_second=1
        export REDIS_POD_NAME_LIST="redis-1,redis-0"
        export SENTINEL_COMPONENT_NAME="redis-sentinel"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.redis-sentinel-headless,sentinel-1.redis-sentinel-headless"
      }
      Before "setup"

      un_setup() {
        unset SENTINEL_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
      }
      After "un_setup"

      It "handles empty primary info retrieved from sentinel"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        build_sentinel_get_master_addr_by_name_command() {
          echo "echo ''"
        }
        get_default_initialize_primary_node() {
          # shellcheck disable=SC2034
          primary="fake-primary1"
          # shellcheck disable=SC2034
          primary_port="fake-primary-port1"
        }
        When call init_or_get_primary_from_redis_sentinel
        The status should be success
        The stdout should include "Empty primary info retrieved from sentinel"
        The stdout should include "Failed to retrieve primary info from sentinel: sentinel-1.redis-sentinel-headless"
        The stdout should include "no primary node found from all redis sentinels, use default primary node."
        The stderr should include "Function 'get_master_addr_by_name_from_sentinel' failed after 1 retries"
        The variable primary should eq "fake-primary1"
        The variable primary_port should eq "fake-primary-port1"
      End
    End
  End
End