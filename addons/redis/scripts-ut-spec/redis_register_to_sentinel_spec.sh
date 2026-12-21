# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_register_to_sentinel_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe 'register_to_sentinel.sh'

  # load the scripts to be tested and dependencies
  Include ../scripts/redis-register-to-sentinel.sh
  Include $common_library_file

  init() {
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "parse_redis_primary_announce_addr()"
    It "parses redis advertised service correctly when matching svc is found"
      export REDIS_ADVERTISED_PORT="redis-redis-redis-advertised-0:31000,redis-redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.1"
      When call parse_redis_primary_announce_addr "redis-redis-0"
      The variable redis_announce_port_value should eq "31000"
      The variable redis_announce_host_value should eq "10.0.0.1"
      The stdout should include "Found matching svcName and port for podName 'redis-redis-0'"
    End

    It "exits with error when no matching svc is found"
      export REDIS_ADVERTISED_PORT="redis-redis-redis-advertised-0:31000,redis-redis-redis-advertised-1:32000"
      export CURRENT_POD_HOST_IP="10.0.0.2"
      When run parse_redis_primary_announce_addr "redis-redis-2"
      The status should be failure
      The stderr should include "Error: No matching svcName and port found for podName 'redis-redis-2'"
    End

    It "ignores parsing when REDIS_ADVERTISED_PORT env is not set"
      unset REDIS_ADVERTISED_PORT
      When call parse_redis_primary_announce_addr "redis-redis-0"
      The status should be success
      The stdout should include "Environment variable REDIS_ADVERTISED_PORT not found. Ignoring."
    End
  End

  Describe 'register_to_sentinel_if_needed()'
    It 'should execute register_to_sentinel_wrapper if SENTINEL_COMPONENT_NAME exists'
      register_to_sentinel_wrapper() {
        echo "mocked register_to_sentinel_wrapper"
      }
      SENTINEL_COMPONENT_NAME=redis-sentinel
      When call register_to_sentinel_if_needed
      The output should include 'redis sentinel component found, register to redis sentinel.'
      The status should be success
    End

    It 'should exit 0 if SENTINEL_COMPONENT_NAME does not exist'
      unset SENTINEL_COMPONENT_NAME
      When call register_to_sentinel_if_needed
      The output should include 'redis sentinel component not found, skip register to sentinel.'
      The status should be success
    End
  End

  Describe 'register_to_sentinel_wrapper()'
    register_to_sentinel() {
      # shellcheck disable=SC2145
      echo "mocked register_to_sentinel $@"
    }

    It 'registers with headless service when REDIS_ADVERTISED_PORT is not set'
      SENTINEL_POD_FQDN_LIST="redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local,redis-redis-sentinel-1.redis-redis-sentinel-headless.default.svc.cluster.local"
      REDIS_POD_NAME_LIST='redis-redis-0,redis-redis-1'
      REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis.default.svc.cluster.local,redis-redis-1.redis-redis.default.svc.cluster.local"
      REDIS_COMPONENT_NAME='redis-redis'

      When call register_to_sentinel_wrapper
      The status should be success
      The stdout should include "register to sentinel:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local with pod fqdn: redis_default_primary_pod_fqdn=redis-redis-0.redis-redis.default.svc.cluster.local, redis_default_service_port=6379"
      The stdout should include "register to sentinel:redis-redis-sentinel-1.redis-redis-sentinel-headless.default.svc.cluster.local with pod fqdn: redis_default_primary_pod_fqdn=redis-redis-0.redis-redis.default.svc.cluster.local, redis_default_service_port=6379"
    End

    It 'registers with advertised service when REDIS_ADVERTISED_PORT is set'
      SENTINEL_POD_FQDN_LIST="redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local,redis-redis-sentinel-1.redis-redis-sentinel-headless.default.svc.cluster.local"
      REDIS_POD_NAME_LIST='redis-redis-0,redis-redis-1'
      REDIS_ADVERTISED_PORT="redis-redis-redis-advertised-0:31001,redis-redis-redis-advertised-1:32002"
      CURRENT_POD_HOST_IP='10.0.0.1'
      REDIS_COMPONENT_NAME='redis-redis'

      When call register_to_sentinel_wrapper
      The status should be success
      The stdout should include "register to sentinel:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local with announce addr: redis_announce_host_value=10.0.0.1, redis_announce_port_value=31001"
      The stdout should include "register to sentinel:redis-redis-sentinel-1.redis-redis-sentinel-headless.default.svc.cluster.local with announce addr: redis_announce_host_value=10.0.0.1, redis_announce_port_value=31001"
    End

    It 'fails if required env vars SENTINEL_POD_FQDN_LIST are not set'
      REDIS_COMPONENT_NAME='redis-redis'
      REDIS_POD_NAME_LIST='redis-redis-0,redis-redis-1'
      unset SENTINEL_POD_FQDN_LIST
      When call register_to_sentinel_wrapper
      The status should be failure
      The stderr should include "Required environment variable SENTINEL_POD_FQDN_LIST is not set"
    End

    It 'fails if required env vars REDIS_COMPONENT_NAME and REDIS_POD_NAME_LIST are not set'
      unset REDIS_COMPONENT_NAME REDIS_POD_NAME_LIST
      When call register_to_sentinel_wrapper
      The stderr should include "Required environment variable REDIS_COMPONENT_NAME and REDIS_POD_NAME_LIST is not set"
      The status should be failure
    End
  End

  Describe 'construct_sentinel_sub_command()'
    It 'constructs the sentinel monitor sub command correctly'
      When call construct_sentinel_sub_command "monitor" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL monitor redis-redis redis-redis-0.redis-redis.default.svc.cluster.local 6379 2"
    End

    It 'constructs the sentinel down-after-milliseconds sub command correctly'
      When call construct_sentinel_sub_command "down-after-milliseconds" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL set redis-redis down-after-milliseconds 20000"
    End

    It 'constructs the sentinel failover-timeout sub command correctly'
      When call construct_sentinel_sub_command "failover-timeout" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL set redis-redis failover-timeout 60000"
    End

    It 'constructs the sentinel parallel-syncs sub command correctly'
      When call construct_sentinel_sub_command "parallel-syncs" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL set redis-redis parallel-syncs 1"
    End

    It 'constructs the sentinel auth-user sub command correctly'
      REDIS_SENTINEL_USER="default"
      When call construct_sentinel_sub_command "auth-user" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL set redis-redis auth-user $REDIS_SENTINEL_USER"
    End

    It 'constructs the sentinel auth-pass sub command correctly'
      REDIS_SENTINEL_PASSWORD="sentinel_password"
      When call construct_sentinel_sub_command "auth-pass" "redis-redis" "redis-redis-0.redis-redis.default.svc.cluster.local" "6379"
      The status should be success
      The variable "sentinel_cli_cmd[*]" should eq "SENTINEL set redis-redis auth-pass $REDIS_SENTINEL_PASSWORD"
    End
  End

  Describe 'register_to_sentinel()'
    It 'registers the redis primary to sentinel'
      get_sentinel_version() { echo 7.0.0; }
      sentinel_host="redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local"
      sentinel_port="26379"
      master_name="redis-redis"
      redis_primary_host="redis-redis-0.redis-redis.default.svc.cluster.local"
      redis_primary_port="6379"
      REDIS_SENTINEL_PASSWORD="sentinel_password"

      check_connectivity() {
        echo "Checking connectivity to $1 on port $2 with password $REDIS_SENTINEL_PASSWORD using redis-cli..."
        return 0
      }

      execute_sentinel_sub_command() {
        local host=$1 port=$2
        shift 2
        echo "host:$host, port:$port Command:$* executed successfully."
        return 0
      }

      get_master_addr_by_name(){
        output=""
        echo "$output"
        return 0
      }

      When call register_to_sentinel $sentinel_host $master_name $redis_primary_host $redis_primary_port
      The status should be success
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL monitor redis-redis redis-redis-0.redis-redis.default.svc.cluster.local 6379 2"
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL set redis-redis down-after-milliseconds 20000 executed successfully."
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL set redis-redis failover-timeout 60000"
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL set redis-redis parallel-syncs 1"
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL set redis-redis auth-user"
      The output should include "host:redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local, port:26379 Command:SENTINEL set redis-redis auth-pass sentinel_password"
      The output should include "redis sentinel register to redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local succeeded!"
    End

    Context 'registering through the wrapper'
      setup_registration() {
        calls=$(mktemp)
        SERVICE_VERSION=6.2.17
        remote_version=6.2.17
        IS_REDIS5=false
        FIXED_POD_IP_ENABLED=false
        CURRENT_POD_IP=10.0.0.5
        SENTINEL_POD_FQDN_LIST=sentinel
        REDIS_COMPONENT_NAME=primary
        REDIS_POD_NAME_LIST=redis-0,redis-1
        pod_fqdn=redis-0.redis-headless.ct-test-ns.svc.cluster.local
        REDIS_POD_FQDN_LIST="$pod_fqdn,redis-1.redis-headless.ct-test-ns.svc.cluster.local"
        REDIS_SENTINEL_USER=sentinel_user
        REDIS_SENTINEL_PASSWORD=test_pass
      }
      Before 'setup_registration'
      After 'rm -f "$calls"'

      sleep() { :; }
      getent() { echo "10.0.0.8 $2"; }
      redis-cli() {
        local cmd="$*"
        echo "$cmd" >> "$calls"
        case "$cmd" in
          *' PING')
            if [[ -n $unreachable_host && $cmd == *"-h $unreachable_host "* ]]; then return 1; fi
            echo PONG ;;
          *' INFO server') printf '# Server\r\nredis_version:%s\r\n' "$remote_version" ;;
          *' INFO replication')
            if [[ $info_error == true ]]; then return 1; fi
            printf '# Replication\r\nrole:%s\r\nconnected_slaves:0\r\n' "${role:-master}" ;;
          *' get-master-addr-by-name '*) echo "$monitored_addr" ;;
          *' SENTINEL RESET '*) echo "${reset_count:-1}" ;;
          *) echo OK ;;
        esac
      }

      register() { CUSTOM_SENTINEL_MASTER_NAME="$1" register_to_sentinel_wrapper; }

      It 'resets the new Redis 6 master after both credentials have been set'
        reset_count=2
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include 'SENTINEL set primary auth-pass test_pass'
        The contents of file "$calls" should include 'SENTINEL set primary auth-user sentinel_user
-h sentinel -p 26379 SENTINEL RESET primary'
      End

      It 'targets a literal custom master name when resetting'
        When run register 'primary*'
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include 'SENTINEL monitor primary* redis'
        The contents of file "$calls" should include 'SENTINEL RESET primary\*'
      End

      It 'resets a Sentinel 5 master after auth-pass when the Ops job has no service version'
        unset SERVICE_VERSION
        remote_version=5.0.12
        IS_REDIS5=true
        SENTINEL_POD_FQDN_LIST=sentinel-0.sentinel-headless.ct-test-ns.svc.cluster.local
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include '-h 10.0.0.5 -p 6379 INFO replication'
        The contents of file "$calls" should include 'SENTINEL monitor primary 10.0.0.5 6379 2'
        The contents of file "$calls" should not include "SENTINEL monitor primary $pod_fqdn"
        The contents of file "$calls" should not include 'auth-user'
        The contents of file "$calls" should include 'SENTINEL set primary auth-pass test_pass
-h 10.0.0.8 -p 26379 SENTINEL RESET primary'
        The contents of file "$calls" should include '-h 10.0.0.8 -p 26379 INFO server'
      End

      It 'skips RESET for Redis 5 with Sentinel 7.4'
        IS_REDIS5=true
        SERVICE_VERSION=5.0.12
        remote_version=7.4.12
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include '-h 10.0.0.8 -p 26379 INFO server'
        The contents of file "$calls" should include "SENTINEL monitor primary $pod_fqdn 6379 2"
        The contents of file "$calls" should not include 'INFO replication'
        The contents of file "$calls" should not include 'SENTINEL RESET'
      End

      It 'resets after authentication for Redis 7.2 with Sentinel 6.2'
        SERVICE_VERSION=7.2.4
        remote_version=6.2.17
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include '-h sentinel -p 26379 INFO server'
        The contents of file "$calls" should include "SENTINEL monitor primary $pod_fqdn 6379 2"
        The contents of file "$calls" should not include 'INFO replication'
        The contents of file "$calls" should include 'SENTINEL set primary auth-user sentinel_user
-h sentinel -p 26379 SENTINEL RESET primary'
      End

      It 'uses the remote Sentinel version in a 6.0 Ops job'
        unset SERVICE_VERSION IS_REDIS5
        remote_version=6.0.20
        REDIS_CLI_TLS_CMD='--tls --insecure'
        REDIS_DEFAULT_PASSWORD=redis_pass
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include 'INFO server'
        The contents of file "$calls" should include '--tls --insecure -h 10.0.0.5 -p 6379 -a redis_pass INFO replication'
        The contents of file "$calls" should include 'SENTINEL monitor primary 10.0.0.5 6379 2'
        The contents of file "$calls" should include 'SENTINEL set primary auth-user sentinel_user'
        The contents of file "$calls" should include 'SENTINEL RESET primary'
      End

      It 'rebuilds a Sentinel without pinging the unavailable former primary'
        remote_version=5.0.12
        IS_REDIS5=true
        unreachable_host=$pod_fqdn
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should not include "-h $pod_fqdn -p 6379 PING"
        The contents of file "$calls" should include '-h 10.0.0.5 -p 6379 PING'
        The contents of file "$calls" should include 'SENTINEL monitor primary 10.0.0.5 6379 2'
      End

      It 'registers a verified IPv6 primary'
        remote_version=6.1.0
        CURRENT_POD_IP=fd00::5
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include '-h fd00::5 -p 6379 INFO replication'
        The contents of file "$calls" should include 'SENTINEL monitor primary fd00::5 6379 2'
      End

      Context "primary role verification"
        Parameters
          slave false
          master true
        End
        It "fails before MONITOR for role $1 and INFO error $2"
          remote_version=6.0.20
          role=$1
          info_error=$2
          When run register
          The status should eq 1
          The stderr should include 'not the Redis primary'
          The stderr should include 'failed after 3 retries'
          The output should not include 'succeeded!'
          The contents of file "$calls" should not include 'SENTINEL monitor'
        End
      End

      Context "Pod IP validation"
        Parameters
          missing ''
          hostname redis-0.redis-headless
        End
        It "rejects an invalid Pod IP ($1)"
          remote_version=5.0.12
          CURRENT_POD_IP=$2
          When run register
          The status should eq 1
          The stderr should include 'CURRENT_POD_IP'
          The output should not include 'succeeded!'
          The contents of file "$calls" should not include 'INFO replication'
          The contents of file "$calls" should not include 'SENTINEL monitor'
        End
      End

      It 'keeps a fixed Pod IP without checking the role on Sentinel 5'
        remote_version=5.0.12
        IS_REDIS5=true
        FIXED_POD_IP_ENABLED=true
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include 'SENTINEL monitor primary 10.0.0.5 6379 2'
        The contents of file "$calls" should not include 'INFO replication'
      End

      It 'keeps the advertised address and port on Sentinel 5'
        remote_version=5.0.12
        REDIS_ADVERTISED_PORT=redis-advertised-0:31000
        CURRENT_POD_HOST_IP=10.0.0.7
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include 'SENTINEL monitor primary 10.0.0.7 31000 2'
        The contents of file "$calls" should not include 'INFO replication'
      End

      It 'keeps existing Redis 6 monitoring state'
        remote_version=6.0.20
        monitored_addr=10.0.0.1
        When run register
        The status should be success
        The output should include 'already monitoring'
        The contents of file "$calls" should not include 'INFO server'
        The contents of file "$calls" should not include 'INFO replication'
        The contents of file "$calls" should not include "-h $pod_fqdn -p 6379 PING"
        The contents of file "$calls" should not include 'SENTINEL monitor'
        The contents of file "$calls" should not include 'SENTINEL RESET'
      End

      It 'fails registration when RESET matches zero masters on every attempt'
        reset_count=0
        When run register
        The status should eq 1
        The stderr should include "failed after 3 retries"
        The stderr should include "SENTINEL RESET did not reset master primary: 0"
        The output should not include 'succeeded!'
      End

      It 'fails before monitoring when the target Sentinel version is unknown'
        remote_version=unknown
        When run register
        The status should eq 1
        The stderr should include 'Cannot determine Sentinel version'
        The output should not include 'succeeded!'
        The contents of file "$calls" should not include 'SENTINEL monitor'
      End

      Parameters
        7.0.0
        8.0.0
      End
      It "leaves the new command connection alone on Sentinel $1"
        remote_version=$1
        When run register
        The status should be success
        The output should include 'succeeded!'
        The contents of file "$calls" should include "SENTINEL monitor primary $pod_fqdn 6379 2"
        The contents of file "$calls" should not include 'INFO replication'
        The contents of file "$calls" should not include 'SENTINEL RESET'
      End
    End
#    It 'fails when connectivity to sentinel host fails'
#      sentinel_host="redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local"
#      sentinel_port="26379"
#      master_name="redis-redis"
#      redis_primary_host="redis-redis-0.redis-redis.default.svc.cluster.local"
#      redis_primary_port="6379"
#
#      check_connectivity() {
#        echo "Checking connectivity to $1 on port $2 with password $REDIS_SENTINEL_PASSWORD using redis-cli..."
#        return 1
#      }
#
#      When call register_to_sentinel
#      The status should be failure
#      The output should include "Error: redis-redis-sentinel-0.redis-redis-sentinel-headless.default.svc.cluster.local is not reachable on port 26379."
#    End
  End
End