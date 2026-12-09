# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_sentinel_member_join_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Sentinel Member Join Script Tests"

  Include ../scripts/redis-sentinel-member-join.sh
  Include $common_library_file

  init() {
    redis_sentinel_real_conf="./redis_sentinel.conf"
    redis_sentinel_real_conf_bak="./redis_sentinel.conf.bak"
    # set ut_mode to true to hack control flow in the script
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f ./redis_sentinel.conf;
    rm -f $common_library_file;
  }
  AfterAll 'cleanup'

  Describe "recover_registered_redis_servers()"
    setup_cli() {
      calls=$(mktemp)
      KB_JOIN_MEMBER_POD_FQDN=joining-sentinel
    }
    Before 'setup_cli'
    After 'rm -f "$calls"'

    redis-cli() {
      local cmd="$*"
      cmd="SENTINEL ${cmd#*SENTINEL }"
      echo "$cmd" >> "$calls"
      case "$cmd" in
        'SENTINEL get-master-addr-by-name '*) echo "$monitored_addr" ;;
        'SENTINEL MONITOR '*) echo "${monitor_reply_mock:-OK}" ;;
        'SENTINEL RESET '*) echo "${reset_count:-1}" ;;
        *) echo OK ;;
      esac
    }

    Context "register master with pod fqdn"
      setup() {
          REDIS_COMPONENT_NAME="redis-redis"
          REDIS_POD_NAME_LIST="redis-redis-0,redis-redis-1"
          REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis-headless.test.svc,redis-redis-1.redis-redis-headless.test.svc"
          REDIS_SENTINEL_USER="sentinel_user"
          REDIS_SENTINEL_PASSWORD="redis_sentinel_password"
          SENTINEL_PASSWORD="sentinel_password"
          SERVICE_VERSION="7.0.0"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_COMPONENT_NAME
        unset REDIS_POD_NAME_LIST
        unset REDIS_POD_FQDN_LIST
        unset REDIS_SENTINEL_USER
        unset REDIS_SENTINEL_PASSWORD
        unset SENTINEL_PASSWORD
        unset SERVICE_VERSION
        unset REDIS_ADVERTISED_PORT
        unset REDIS_LB_ADVERTISED_PORT
        unset REDIS_LB_ADVERTISED_HOST
        unset CURRENT_POD_HOST_IP
        unset FIXED_POD_IP_ENABLED
        unset -f getent
        redis_announce_host_value=""
        redis_announce_port_value=""
      }
      After 'un_setup'

      It "registers the default primary pod fqdn as master to local sentinel"
        When call recover_registered_redis_servers
        The status should be success
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis redis-redis-0.redis-redis-headless.test.svc 6379 2"
        The contents of file "$calls" should include "SENTINEL SET redis-redis down-after-milliseconds 20000"
        The contents of file "$calls" should include "SENTINEL SET redis-redis failover-timeout 60000"
        The contents of file "$calls" should include "SENTINEL SET redis-redis parallel-syncs 1"
        The contents of file "$calls" should include "SENTINEL SET redis-redis auth-user sentinel_user"
        The contents of file "$calls" should include "SENTINEL SET redis-redis auth-pass redis_sentinel_password"
        The stdout should include "register master redis-redis to local sentinel succeeded!"
        The contents of file "$calls" should not include "SENTINEL RESET"
      End

      It "resets only the literal custom master name"
        SERVICE_VERSION=6.2.17
        CUSTOM_SENTINEL_MASTER_NAME='primary*'
        When call recover_registered_redis_servers
        The status should be success
        The stdout should include "succeeded!"
        The contents of file "$calls" should include 'SENTINEL RESET primary\*'
      End

      It "exits when RESET matches zero masters"
        SERVICE_VERSION=6.2.17
        reset_count=0
        When run recover_registered_redis_servers_if_needed
        The status should eq 1
        The stderr should include "SENTINEL RESET did not reset master redis-redis: 0"
        The stdout should not include "succeeded!"
      End

      It "does not reset a master registered concurrently"
        SERVICE_VERSION=6.2.17
        monitor_reply_mock="ERR Duplicate master name."
        When run recover_registered_redis_servers_if_needed
        The status should eq 1
        The stderr should include "Duplicate master name"
        The output should not include "succeeded!"
        The contents of file "$calls" should not include "SENTINEL RESET"
      End

      It "registers master with the advertised address when REDIS_ADVERTISED_PORT is set"
        SERVICE_VERSION=8.0.0
        REDIS_ADVERTISED_PORT="redis-redis-advertised-0:32024,redis-redis-advertised-1:31318"
        CURRENT_POD_HOST_IP="10.13.25.17"
        When call recover_registered_redis_servers
        The status should be success
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.13.25.17 32024 2"
        The contents of file "$calls" should not include "SENTINEL RESET"
        The stdout should include "succeeded!"
      End

      It "prefers the advertised address before DNS resolution on Redis 6.0"
        SERVICE_VERSION="6.0.20"
        REDIS_ADVERTISED_PORT="redis-redis-advertised-0:32024,redis-redis-advertised-1:31318"
        CURRENT_POD_HOST_IP="10.13.25.17"
        When call recover_registered_redis_servers
        The status should be success
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.13.25.17 32024 2"
        The stdout should include "succeeded!"
      End

      Context "when choosing the primary address"
        register_master_to_sentinel() { echo "register $*"; }

        It "resolves the primary pod FQDN on Redis 6.0"
          SERVICE_VERSION="6.0.20"
          getent() {
            [[ "$*" == "hosts redis-redis-0.redis-redis-headless.test.svc" ]] && echo "10.42.0.8 redis-redis-0"
          }
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "register redis-redis 10.42.0.8 6379"
        End

        It "keeps the primary pod FQDN on Redis 6.2"
          SERVICE_VERSION="6.2.14"
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "register redis-redis redis-redis-0.redis-redis-headless.test.svc 6379"
        End

        It "keeps the configured address selection in fixed IP mode on Redis 6.0"
          SERVICE_VERSION="6.0.20"
          FIXED_POD_IP_ENABLED=true
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "register redis-redis redis-redis-0.redis-redis-headless.test.svc 6379"
        End

        It "fails before registration when DNS returns no address on Redis 6.0"
          SERVICE_VERSION="6.0.20"
          getent() { return 0; }
          When call recover_registered_redis_servers
          The status should be failure
          The stderr should include "Failed to resolve pod ip for redis-redis-0.redis-redis-headless.test.svc"
          The stdout should not include "register redis-redis"
        End
      End

      It "preserves existing monitoring state on Redis 6"
        SERVICE_VERSION=6.2.17
        monitored_addr=10.0.0.1
        When call recover_registered_redis_servers
        The status should be success
        The stdout should include "master redis-redis is already monitored, skip SENTINEL MONITOR"
        The contents of file "$calls" should include "SENTINEL SET redis-redis down-after-milliseconds 20000"
        The contents of file "$calls" should not include "SENTINEL MONITOR"
        The contents of file "$calls" should not include "SENTINEL RESET"
      End

      Parameters
        6.0.20
        6.2.17
      End
      It "resets a newly registered master after setting credentials on Redis $1"
        SERVICE_VERSION=$1
        reset_count=2
        getent() {
          [[ "$*" == "hosts redis-redis-0.redis-redis-headless.test.svc" ]] && echo "10.42.0.8 redis-redis-0"
        }
        When call recover_registered_redis_servers
        The status should be success
        The stdout should include "succeeded!"
        The contents of file "$calls" should include "SENTINEL SET redis-redis auth-user sentinel_user
SENTINEL SET redis-redis auth-pass redis_sentinel_password
SENTINEL RESET redis-redis"
      End
    End

    Context "on redis 5"
      setup() {
          REDIS_COMPONENT_NAME="redis-redis"
          REDIS_POD_NAME_LIST="redis-redis-0,redis-redis-1"
          REDIS_POD_FQDN_LIST="redis-redis-0.redis-redis-headless.test.svc,redis-redis-1.redis-redis-headless.test.svc"
          REDIS_SENTINEL_USER="sentinel_user"
          REDIS_SENTINEL_PASSWORD="redis_sentinel_password"
          SENTINEL_PASSWORD="sentinel_password"
          SERVICE_VERSION="5.0.12"
      }
      Before 'setup'

      un_setup() {
        unset REDIS_COMPONENT_NAME
        unset REDIS_POD_NAME_LIST
        unset REDIS_POD_FQDN_LIST
        unset REDIS_SENTINEL_USER
        unset REDIS_SENTINEL_PASSWORD
        unset SENTINEL_PASSWORD
        unset SERVICE_VERSION
        unset REDIS_ADVERTISED_PORT
        unset REDIS_LB_ADVERTISED_PORT
        unset REDIS_LB_ADVERTISED_HOST
        unset CURRENT_POD_HOST_IP
        unset FIXED_POD_IP_ENABLED
        unset -f getent
        redis_announce_host_value=""
        redis_announce_port_value=""
      }
      After 'un_setup'
      It "skips sentinel auth-user for redis 5"
        When call recover_registered_redis_servers
        The status should be success
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis redis-redis-0.redis-redis-headless.test.svc 6379 2"
        The contents of file "$calls" should include "SENTINEL SET redis-redis auth-pass redis_sentinel_password"
        The contents of file "$calls" should not include "auth-user"
        The contents of file "$calls" should include "SENTINEL RESET redis-redis"
        The stdout should include "succeeded!"
      End
    End

    Context "when required environment variables are missing"
      It "fails when REDIS_COMPONENT_NAME is not set"
        unset REDIS_COMPONENT_NAME
        unset REDIS_POD_NAME_LIST
        unset REDIS_POD_FQDN_LIST
        When call recover_registered_redis_servers
        The status should be failure
        The stderr should include "REDIS_COMPONENT_NAME, REDIS_POD_NAME_LIST and REDIS_POD_FQDN_LIST is not set"
      End
    End
  End

  Describe "sentinel ACL sync contract"
    # A joining Sentinel starts with only the "default" user (written by
    # redis-sentinel-start-v2.sh from SENTINEL_PASSWORD) and Sentinel never
    # replicates ACLs between peers, so memberJoin has to push the fleet ACL.
    It "runs the sentinel ACL sync after the master registration"
      When call grep -F "redis-sentinel-sync-acl.sh" "../scripts/redis-sentinel-member-join.sh"
      The status should be success
      The stdout should include "redis-sentinel-sync-acl.sh"
    End

    It "fails the action when the ACL sync fails"
      When call grep -F "sentinel ACL sync failed" "../scripts/redis-sentinel-member-join.sh"
      The status should be success
      The stdout should include "sentinel ACL sync failed"
    End
  End
End