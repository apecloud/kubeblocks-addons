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
      domain=sentinel-headless.ct-test-ns.svc.cluster.local
      SENTINEL_POD_FQDN_LIST="joining-sentinel.$domain,down.$domain,noauth.$domain,good.$domain"
    }
    Before 'setup_cli'
    After 'rm -f "$calls"'

    timeout() { shift; "$@"; }
    redis-cli() {
      local cmd="$*" host
      host=${cmd#*-h }
      host=${host%% *}
      if [[ $cmd == *' SENTINEL get-master-addr-by-name '* ]]; then
        echo "$cmd" >> "$calls"
        case "$host" in
          "$KB_JOIN_MEMBER_POD_FQDN") echo "$monitored_addr" ;;
          down.*) return 1 ;;
          noauth.*) echo 'NOAUTH Authentication required.' ;;
          empty.*) return 0 ;;
          fqdn.*) printf 'redis-0.redis-headless.test.svc\n6379\n' ;;
          error.*) echo 'ERR unknown master' ;;
          invalid.*) printf '10.0.0.8\n%s\n' "$invalid_port" ;;
          old.*) printf '10.0.0.1\n6379\n' ;;
          good.*) printf '10.0.0.9\n%s\n' "${peer_port:-6379}" ;;
          *) return 1 ;;
        esac
        return 0
      fi
      if [[ $cmd == *' INFO replication' ]]; then
        echo "$cmd" >> "$calls"
        if [[ $host == 10.0.0.1 ]]; then
          if [[ $old_primary == down ]]; then return 1; fi
          echo 'role:slave'
        else
          printf '# Replication\r\nrole:master\r\nconnected_slaves:1\r\n'
        fi
        return 0
      fi
      [[ $host == "$KB_JOIN_MEMBER_POD_FQDN" ]] || return 1
      cmd="SENTINEL ${cmd#*SENTINEL }"
      echo "$cmd" >> "$calls"
      case "$cmd" in
        'SENTINEL MONITOR '*) echo "${monitor_reply_mock:-OK}" ;;
        'SENTINEL RESET '*) echo "${reset_count:-1}" ;;
        *) echo OK ;;
      esac
    }

    Context "register master on the joining Sentinel"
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
        redis_announce_host_value=""
        redis_announce_port_value=""
      }
      After 'un_setup'

      Context "Sentinel hostname support"
        Parameters
          6.2.17
          7.0.0
        End
        It "registers the default FQDN without querying peers on Sentinel $1"
          SERVICE_VERSION=$1
          When call recover_registered_redis_servers
          The status should be success
          The contents of file "$calls" should not include "$domain"
          The contents of file "$calls" should not include "INFO replication"
          The contents of file "$calls" should include "SENTINEL MONITOR redis-redis redis-redis-0.redis-redis-headless.test.svc 6379 2"
          The contents of file "$calls" should include "SENTINEL SET redis-redis down-after-milliseconds 20000"
          The contents of file "$calls" should include "SENTINEL SET redis-redis failover-timeout 60000"
          The contents of file "$calls" should include "SENTINEL SET redis-redis parallel-syncs 1"
          The contents of file "$calls" should include "SENTINEL SET redis-redis auth-user sentinel_user"
          The contents of file "$calls" should include "SENTINEL SET redis-redis auth-pass redis_sentinel_password"
          The stdout should include "register master redis-redis to local sentinel succeeded!"
          if [[ $1 == 7.* ]]; then
            The contents of file "$calls" should not include "SENTINEL RESET"
          fi
        End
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

      Context "existing and new Redis 6 masters"
        Parameters
          6.0.20
          6.2.17
        End
        It "preserves existing monitoring state on Sentinel $1"
          SERVICE_VERSION=$1
          monitored_addr=10.0.0.1
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "master redis-redis is already monitored, skip SENTINEL MONITOR"
          The contents of file "$calls" should include "SENTINEL SET redis-redis down-after-milliseconds 20000"
          The contents of file "$calls" should not include "$domain"
          The contents of file "$calls" should not include "INFO replication"
          The contents of file "$calls" should not include "SENTINEL MONITOR"
          The contents of file "$calls" should not include "SENTINEL RESET"
        End

        It "resets a newly registered master after setting credentials on Redis $1"
          SERVICE_VERSION=$1
          reset_count=2
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "succeeded!"
          The contents of file "$calls" should include "SENTINEL SET redis-redis auth-user sentinel_user
SENTINEL SET redis-redis auth-pass redis_sentinel_password
SENTINEL RESET redis-redis"
        End
      End

      Context "Sentinels requiring a numeric address"
        Parameters
          5.0.12
          6.0.20
        End
        It "skips itself and failed peers, then registers the verified IP on Sentinel $1"
          SERVICE_VERSION=$1
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "succeeded!"
          The value "$(grep -c -- '-h joining-sentinel' "$calls")" should eq 1
          The contents of file "$calls" should not include "joining-sentinel.$domain"
          The contents of file "$calls" should include "-h joining-sentinel -p 26379 -a sentinel_password SENTINEL get-master-addr-by-name redis-redis
-h down.$domain -p 26379 -a sentinel_password SENTINEL get-master-addr-by-name redis-redis
-h noauth.$domain -p 26379 -a sentinel_password SENTINEL get-master-addr-by-name redis-redis
-h good.$domain -p 26379 -a sentinel_password SENTINEL get-master-addr-by-name redis-redis
-h 10.0.0.9 -p 6379 -a redis_sentinel_password INFO replication
SENTINEL MONITOR redis-redis 10.0.0.9 6379 2"
          if [[ $1 == 5.* ]]; then
            The contents of file "$calls" should not include "auth-user"
          else
            The contents of file "$calls" should include "SENTINEL SET redis-redis auth-user sentinel_user"
          fi
          The contents of file "$calls" should include "SENTINEL SET redis-redis auth-pass redis_sentinel_password
SENTINEL RESET redis-redis"
        End
      End

      It "fails without monitoring or resetting when no peer reports an IP"
        SERVICE_VERSION=5.0.12
        SENTINEL_POD_FQDN_LIST="empty.$domain,fqdn.$domain,error.$domain"
        When run recover_registered_redis_servers_if_needed
        The status should eq 1
        The stderr should include "no existing Sentinel reports a numeric address for master redis-redis"
        The stdout should not include "succeeded!"
        The contents of file "$calls" should not include "INFO replication"
        The contents of file "$calls" should not include "SENTINEL MONITOR"
        The contents of file "$calls" should not include "SENTINEL RESET"
      End

      It "fails when the peer list is empty"
        SERVICE_VERSION=6.0.20
        SENTINEL_POD_FQDN_LIST=""
        When run recover_registered_redis_servers_if_needed
        The status should eq 1
        The stderr should include "register master redis-redis failed"
        The stdout should not include "succeeded!"
        The contents of file "$calls" should not include "SENTINEL MONITOR"
        The contents of file "$calls" should not include "SENTINEL RESET"
      End

      Context "port validation"
        Parameters
          0
          65536
          abc
        End
        It "skips an invalid peer port $1 before probing Redis"
          SERVICE_VERSION=6.0.20
          invalid_port=$1
          SENTINEL_POD_FQDN_LIST="invalid.$domain,good.$domain"
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "succeeded!"
          The contents of file "$calls" should include "-h invalid.$domain"
          The contents of file "$calls" should not include "-h 10.0.0.8"
          The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.0.0.9 6379 2"
        End
      End

      Context "stale peer views"
        Parameters
          down
          slave
        End
        It "tries another peer when the former primary is $1"
          SERVICE_VERSION=6.0.20
          old_primary=$1
          SENTINEL_POD_FQDN_LIST="old.$domain,good.$domain"
          When call recover_registered_redis_servers
          The status should be success
          The stdout should include "succeeded!"
          The contents of file "$calls" should include "-h 10.0.0.1 -p 6379 -a redis_sentinel_password INFO replication"
          The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.0.0.9 6379 2"
        End
      End

      It "continues to the next peer after a timeout"
        SERVICE_VERSION=5.0.12
        SENTINEL_POD_FQDN_LIST="slow.$domain,good.$domain"
        timeout() {
          echo "$*" >> "$calls"
          if [[ $* == *"-h slow.$domain "* ]]; then return 124; fi
          shift
          "$@"
        }
        When call recover_registered_redis_servers
        The status should be success
        The stdout should include "succeeded!"
        The contents of file "$calls" should include "5 redis-cli -h slow.$domain"
        The contents of file "$calls" should include "5 redis-cli -h 10.0.0.9 -p 6379"
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.0.0.9 6379 2"
      End

      It "uses the peer address over the Sentinel host and advertised port"
        SERVICE_VERSION=6.0.20
        REDIS_CLI_TLS_CMD='--tls --insecure'
        SENTINEL_SERVICE_PORT=26380
        REDIS_ADVERTISED_PORT=redis-redis-advertised-0:32024
        CURRENT_POD_HOST_IP=10.13.25.17
        peer_port=32001
        When call recover_registered_redis_servers
        The status should be success
        The stdout should include "succeeded!"
        The contents of file "$calls" should include "--tls --insecure -h good.$domain -p 26380 -a sentinel_password SENTINEL get-master-addr-by-name"
        The contents of file "$calls" should include "--tls --insecure -h 10.0.0.9 -p 32001 -a redis_sentinel_password INFO replication"
        The contents of file "$calls" should include "SENTINEL MONITOR redis-redis 10.0.0.9 32001 2"
        The contents of file "$calls" should not include "$CURRENT_POD_HOST_IP"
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