# shellcheck shell=bash
# shellcheck disable=SC2034

should_skip_when_shell_type_and_version_invalid() {
  if validate_shell_type_and_version "bash" 4 &>/dev/null; then
    return 1
  fi
  echo "redis5_start_spec.sh skip case because dependency bash version 4 or higher is not installed."
  return 0
}

source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis5 Start Bash Script Tests"
  Include ../scripts/redis5-start.sh
  Include $common_library_file

  init() {
    redis_real_conf="./redis.conf"
    redis_acl_file="./users.acl"
    redis_acl_file_bak="./users.acl.bak"
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $redis_real_conf
    rm -f $redis_acl_file
    rm -f $common_library_file
  }
  AfterAll 'cleanup'

  Describe "build_redis_default_accounts()"
    Context "when REDIS_DEFAULT_PASSWORD is set"
      setup() {
        echo "" > $redis_real_conf
        export REDIS_DEFAULT_PASSWORD="mypass123"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After 'un_setup'

      It "uses requirepass and masterauth (Redis 5 style, no ACL)"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "protected-mode yes"
        The contents of file "$redis_real_conf" should include "requirepass mypass123"
        The contents of file "$redis_real_conf" should include "masterauth mypass123"
        The contents of file "$redis_real_conf" should not include "aclfile"
      End
    End

    Context "when REDIS_DEFAULT_PASSWORD is not set"
      setup() {
        echo "" > $redis_real_conf
        unset REDIS_DEFAULT_PASSWORD
      }
      Before 'setup'

      It "disables protected mode"
        When call build_redis_default_accounts
        The status should be success
        The stdout should include "build default accounts succeeded!"
        The contents of file "$redis_real_conf" should include "protected-mode no"
        The contents of file "$redis_real_conf" should not include "requirepass"
        The contents of file "$redis_real_conf" should not include "masterauth"
      End
    End
  End

  Describe "build_announce_ip_and_port()"
    Context "when advertised svc host and port are set"
      setup() {
        echo "" > $redis_real_conf
        redis_announce_host_value="172.0.0.1"
        redis_announce_port_value="31000"
      }
      Before 'setup'

      un_setup() {
        unset redis_announce_host_value
        unset redis_announce_port_value
      }
      After 'un_setup'

      It "uses nodeport announce"
        When call build_announce_ip_and_port
        The contents of file "$redis_real_conf" should include "replica-announce-port 31000"
        The contents of file "$redis_real_conf" should include "replica-announce-ip 172.0.0.1"
        The stdout should include "redis use nodeport 172.0.0.1:31000 to announce"
      End
    End

    Context "when fixed pod IP is enabled"
      setup() {
        echo "" > $redis_real_conf
        unset redis_announce_host_value
        unset redis_announce_port_value
        export FIXED_POD_IP_ENABLED="true"
        export CURRENT_POD_IP="10.42.0.5"
      }
      Before 'setup'

      un_setup() {
        unset FIXED_POD_IP_ENABLED
        unset CURRENT_POD_IP
        rm -f /data/.fixed_pod_ip_enabled 2>/dev/null
      }
      After 'un_setup'

      It "uses fixed pod IP for announce"
        When call build_announce_ip_and_port
        The contents of file "$redis_real_conf" should include "replica-announce-ip 10.42.0.5"
        The stdout should include "redis use immutable pod ip 10.42.0.5 to announce"
        The stderr should be defined
      End
    End

    Context "when no advertise and no fixed IP (Redis 5 uses pod IP, not fqdn)"
      setup() {
        echo "" > $redis_real_conf
        unset redis_announce_host_value
        unset redis_announce_port_value
        unset FIXED_POD_IP_ENABLED
        export CURRENT_POD_IP="10.42.0.6"
      }
      Before 'setup'

      un_setup() {
        unset CURRENT_POD_IP
      }
      After 'un_setup'

      It "uses pod IP for announce (Redis 5 sentinel does not support hostnames)"
        When call build_announce_ip_and_port
        The contents of file "$redis_real_conf" should include "replica-announce-ip 10.42.0.6"
        The stdout should include "redis use kb pod fqdn"
      End
    End
  End

  Describe "build_redis_service_port()"
    Context "when SERVICE_PORT env is set"
      setup() {
        echo "" > $redis_real_conf
        export SERVICE_PORT="6380"
      }
      Before 'setup'

      un_setup() {
        unset SERVICE_PORT
      }
      After 'un_setup'

      It "uses the custom port"
        When call build_redis_service_port
        The contents of file "$redis_real_conf" should include "port 6380"
      End
    End

    Context "when SERVICE_PORT env is not set"
      setup() {
        echo "" > $redis_real_conf
        unset SERVICE_PORT
      }
      Before 'setup'

      It "defaults to port 6379"
        When call build_redis_service_port
        The contents of file "$redis_real_conf" should include "port 6379"
        The stdout should be defined
      End
    End
  End

  Describe "extract_lb_host_by_svc_name()"
    It "extracts LB host for matching svc name"
      export REDIS_LB_ADVERTISED_HOST="redis-0:10.0.0.1,redis-1:10.0.0.2"
      When call extract_lb_host_by_svc_name "redis-0"
      The output should eq "10.0.0.1"
    End

    It "extracts LB host for second svc"
      export REDIS_LB_ADVERTISED_HOST="redis-0:10.0.0.1,redis-1:10.0.0.2"
      When call extract_lb_host_by_svc_name "redis-1"
      The output should eq "10.0.0.2"
    End

    It "returns empty when no match"
      export REDIS_LB_ADVERTISED_HOST="redis-0:10.0.0.1,redis-1:10.0.0.2"
      When call extract_lb_host_by_svc_name "redis-2"
      The output should eq ""
    End
  End

  Describe "parse_redis_announce_addr()"
    It "parses advertised port with matching pod ordinal"
      export REDIS_ADVERTISED_PORT="redis-redis-advertised-0:31000,redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.1"
      When call parse_redis_announce_addr "redis-redis-0"
      The variable redis_announce_port_value should eq "31000"
      The variable redis_announce_host_value should eq "10.0.0.1"
      The stdout should include "Found matching svcName and port for podName 'redis-redis-0'"
    End

    It "exits with error when no matching pod ordinal"
      export REDIS_ADVERTISED_PORT="redis-redis-advertised-0:31000,redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.2"
      When run parse_redis_announce_addr "redis-redis-2"
      The status should be failure
      The stdout should include "Error: No matching svcName and port found for podName 'redis-redis-2'"
    End

    It "ignores when REDIS_ADVERTISED_PORT is not set"
      unset REDIS_ADVERTISED_PORT
      When call parse_redis_announce_addr "redis-redis-0"
      The status should be success
      The stdout should include "Environment variable REDIS_ADVERTISED_PORT not found. Ignoring."
    End

    It "uses host network port when available and no advertised port"
      unset REDIS_ADVERTISED_PORT
      export REDIS_HOST_NETWORK_PORT="6380"
      export CURRENT_POD_HOST_IP="192.168.1.100"
      When call parse_redis_announce_addr "redis-redis-0"
      The status should be success
      The variable redis_announce_port_value should eq "6380"
      The variable redis_announce_host_value should eq "192.168.1.100"
      The stdout should include "redis is in host network mode"
    End

    It "uses LB host when available"
      export REDIS_ADVERTISED_PORT="redis-redis-advertised-0:31000"
      export REDIS_LB_ADVERTISED_HOST="redis-redis-advertised-0:lb.example.com"
      export CURRENT_POD_HOST_IP="10.0.0.1"
      When call parse_redis_announce_addr "redis-redis-0"
      The variable redis_announce_host_value should eq "lb.example.com"
      The variable redis_announce_port_value should eq "6379"
      The stdout should include "Found load balancer host"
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
        getent() { echo "10.0.0.8 $2"; }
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
    Context "matching with pod name"
      un_setup() {
        unset CURRENT_POD_NAME
        unset REDIS_COMPONENT_NAME
        unset primary
      }
      After 'un_setup'

      It "returns true when pod name prefix matches primary"
        export CURRENT_POD_NAME="redis-redis-0"
        export REDIS_COMPONENT_NAME="redis-redis"
        primary="redis-redis-0.redis-redis-headless.default"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with name mapping"
      End

      It "returns false when pod name does not match"
        export CURRENT_POD_NAME="redis-redis-1"
        export REDIS_COMPONENT_NAME="redis-redis"
        primary="redis-redis-0.redis-redis-headless.default"
        When call check_current_pod_is_primary
        The status should be failure
      End
    End

    Context "matching with pod IP"
      setup() {
        export CURRENT_POD_NAME="redis-redis-0"
        export CURRENT_POD_IP="10.0.0.1"
        export REDIS_COMPONENT_NAME="redis-redis"
        service_port="6379"
        primary="10.0.0.1"
        primary_port="6379"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_POD_IP
        unset CURRENT_POD_NAME
        unset REDIS_COMPONENT_NAME
        unset service_port
        unset primary
        unset primary_port
      }
      After 'un_setup'

      It "returns true when pod IP and service port match"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with pod ip mapping"
      End
    End

    Context "matching with advertised svc"
      setup() {
        export CURRENT_POD_NAME="redis-redis-0"
        export CURRENT_POD_IP="10.0.0.1"
        export REDIS_COMPONENT_NAME="redis-redis"
        service_port="6379"
        redis_announce_host_value="172.0.0.1"
        redis_announce_port_value="31000"
      }
      Before "setup"

      un_setup() {
        unset CURRENT_POD_IP
        unset CURRENT_POD_NAME
        unset REDIS_COMPONENT_NAME
        unset service_port
        unset primary
        unset primary_port
        unset redis_announce_host_value
        unset redis_announce_port_value
      }
      After 'un_setup'

      It "returns true when advertised host and port match"
        primary="172.0.0.1"
        primary_port="31000"
        When call check_current_pod_is_primary
        The status should be success
        The stdout should include "current pod is primary with advertised svc mapping"
      End

      It "returns false when advertised host and port do not match"
        primary="172.0.0.1"
        primary_port="32000"
        When call check_current_pod_is_primary
        The status should be failure
        The stdout should include "redis advertised svc host and port exist but not match"
      End
    End
  End

  Describe "build_sentinel_get_master_addr_by_name_command()"
    It "builds command without password"
      export REDIS_COMPONENT_NAME="redis-redis"
      export SENTINEL_SERVICE_PORT="26379"
      unset SENTINEL_PASSWORD
      When call build_sentinel_get_master_addr_by_name_command "sentinel1.headless"
      The output should eq "timeout 5 redis-cli -h sentinel1.headless -p 26379 sentinel get-master-addr-by-name redis-redis"
    End

    It "builds command with password"
      export REDIS_COMPONENT_NAME="redis-redis"
      export SENTINEL_SERVICE_PORT="26379"
      export SENTINEL_PASSWORD="mysentpass"
      When call build_sentinel_get_master_addr_by_name_command "sentinel1.headless"
      The output should eq "timeout 5 redis-cli -h sentinel1.headless -p 26379 -a mysentpass sentinel get-master-addr-by-name redis-redis"
    End
  End

  Describe "get_master_addr_by_name_from_sentinel()"
    It "retrieves primary info successfully"
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo '172.18.0.3 31081'"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.headless"
      The status should be success
      The stdout should include "Successfully retrieved primary info from sentinel"
    End

    It "handles empty primary info"
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo ''"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.headless"
      The status should be failure
      The stdout should include "Empty primary info retrieved from sentinel"
    End

    It "masks password in log output"
      SENTINEL_PASSWORD="secretpass"
      build_sentinel_get_master_addr_by_name_command() {
        echo "echo 'secretpass'"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.headless"
      The status should be failure
      The stdout should include "********"
      The stdout should not include "secretpass"
    End

    It "handles timeout (exit 124)"
      build_sentinel_get_master_addr_by_name_command() {
        echo "return 124"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.headless"
      The status should be failure
      The stdout should include "Timeout occurred while retrieving primary info from sentinel"
    End

    It "handles other errors"
      build_sentinel_get_master_addr_by_name_command() {
        echo "return 1"
      }
      When call get_master_addr_by_name_from_sentinel "sentinel1.headless"
      The status should be failure
      The stdout should include "Error occurred while retrieving primary info from sentinel"
    End
  End

  Describe "get_default_initialize_primary_node()"
    Context "when min lex pod fqdn exists"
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

      It "selects the min lex pod as primary"
        When call get_default_initialize_primary_node
        The variable primary should eq "redis-0.redis-headless.default"
        The variable primary_port should eq "6379"
        The stdout should include "get the minimum lexicographical order pod name"
      End
    End

    Context "when min lex pod fqdn does not exist"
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

      It "exits with error"
        When run get_default_initialize_primary_node
        The status should be failure
        The stdout should include "Error: Failed to get min lexicographical order pod"
      End
    End
  End

  Describe "build_redis_conf()"
    Context "when config file has stale content from CONFIG REWRITE"
      setup() {
        echo "loadmodule /opt/redis-stack/lib/redisearch.so" > "$redis_real_conf"
        echo "loadmodule /opt/redis-stack/lib/redistimeseries.so" >> "$redis_real_conf"
        echo "" > "$redis_acl_file"
        redis_template_conf="/etc/conf/redis.conf"
        load_redis_template_conf() {
          echo "include $redis_template_conf" >> "$redis_real_conf"
        }
        build_announce_ip_and_port() { :; }
        build_redis_service_port() { :; }
        build_replicaof_config() { :; }
        rebuild_redis_acl_file() { :; }
        build_redis_default_accounts() { :; }
      }
      Before "setup"

      un_setup() {
        rm -f "$redis_real_conf"
      }
      After "un_setup"

      It "truncates stale content before building"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        When call build_redis_conf
        The status should be success
        The contents of file "$redis_real_conf" should not include "loadmodule"
        The contents of file "$redis_real_conf" should include "include /etc/conf/redis.conf"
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

      It "falls back to default primary"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        get_default_initialize_primary_node() {
          primary="fake-primary"
          primary_port="fake-port"
        }
        When call init_or_get_primary_from_redis_sentinel
        The status should be success
        The stdout should include "SENTINEL_COMPONENT_NAME env is not set"
        The variable primary should eq "fake-primary"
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

      It "exits with error"
        Skip if "shell type and version unmatch, please check!" should_skip_when_shell_type_and_version_invalid
        When run init_or_get_primary_from_redis_sentinel
        The status should be failure
        The stdout should include "Error: Required environment variable SENTINEL_POD_FQDN_LIST is not set."
      End
    End
  End
End
