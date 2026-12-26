# shellcheck shell=bash
# ShellSpec calls hooks and mocks by name and reads the script's variables.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "valkey_member_leave_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# shellcheck source=/dev/null
source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Valkey Member-Leave Bash Script Tests"
  Include $common_library_file
  Include ../scripts/valkey-member-leave.sh

  init() {
    ut_mode="true"
    export SERVICE_PORT="6379"
    export SENTINEL_SERVICE_PORT="26379"
  }
  BeforeAll "init"

  cleanup() {
    rm -f "${common_library_file}"
    unset SERVICE_PORT
    unset SENTINEL_SERVICE_PORT
  }
  AfterAll "cleanup"

  Describe "build_data_cli()"
    _build_data_cli_as_string() {
      build_data_cli "$@"
      # shellcheck disable=SC2154
      printf '%s\n' "${_data_cli_cmd[*]}"
    }

    Context "with password"
      setup() {
        export VALKEY_DEFAULT_PASSWORD="mypass"
      }
      Before "setup"

      teardown() {
        unset VALKEY_DEFAULT_PASSWORD
      }
      After "teardown"

      It "includes --no-auth-warning and -a flag"
        When call _build_data_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "--no-auth-warning"
        The stdout should include "-a mypass"
        The stdout should include "-h valkey-0.headless.default.svc.cluster.local"
      End
    End

    Context "without password"
      setup() {
        unset VALKEY_DEFAULT_PASSWORD
      }
      Before "setup"

      It "includes --no-auth-warning and no -a flag"
        When call _build_data_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "--no-auth-warning"
        The stdout should not include " -a "
      End
    End
  End

  Describe "build_sentinel_cli()"
    _build_sentinel_cli_as_string() {
      build_sentinel_cli "$@"
      # shellcheck disable=SC2154
      printf '%s\n' "${_sentinel_cli_cmd[*]}"
    }

    Context "with Sentinel password"
      setup() {
        export SENTINEL_PASSWORD="sentpass"
      }
      Before "setup"

      teardown() {
        unset SENTINEL_PASSWORD
      }
      After "teardown"

      It "includes --no-auth-warning and -a flag on sentinel port"
        When call _build_sentinel_cli_as_string "sentinel-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "--no-auth-warning"
        The stdout should include "-a sentpass"
        The stdout should include "-p 26379"
      End
    End
  End

  sentinel_info() {
    case "$1" in
      timeout) return 124 ;;
      partial) printf 'valkey_version:9.2.2\r\n'; return 1 ;;
      denied) printf '# Server\r\nNOAUTH Authentication required.\r\n' ;;
      empty) return 0 ;;
      duplicate) printf 'valkey_version:9.2.2\r\nvalkey_version:9.2.2\r\n' ;;
      missing) printf '# Server\r\nredis_version:7.2.4\r\n' ;;
      redis-only) printf 'redis_version:9.2.2\r\n' ;;
      *) printf '# Server\r\nredis_version:7.2.4\r\nvalkey_version:%s\r\n' "$1" ;;
    esac
  }

  Describe "member_leave_main()"
    setup_cluster() {
      unset VALKEY_DEFAULT_PASSWORD SENTINEL_PASSWORD VALKEY_CLI_TLS_ARGS
      KB_LEAVE_MEMBER_POD_NAME="vk-1"
      KB_LEAVE_MEMBER_POD_FQDN="vk-1.svc"
      VALKEY_COMPONENT_NAME="vk"
      VALKEY_POD_FQDN_LIST="vk-0.svc,vk-1.svc,vk-2.svc"
      SENTINEL_COMPONENT_NAME=""
      SENTINEL_POD_FQDN_LIST=""
      mock_role=""
      peer0_role=master
      peer2_role=slave
      reported_host=vk-1.svc
      reported_id=id1
      promoted_host=vk-0.svc
      promoted_id=id0
      version=9.2.2
      failover_reply=OK
      failover_rc=0
      legacy_reply=OK
      legacy_rc=0
      calls="${SHELLSPEC_TMPBASE}/member-leave-calls"
      : > "$calls"
    }
    Before "setup_cluster"

    getent() {
      [ "$*" = "hosts vk-1.svc" ] || return 1
      echo "10.0.0.1 vk-1.svc"
    }

    sleep_when_ut_mode_false() {
      echo "sleep $1" >> "$calls"
      reported_host="$promoted_host"
      reported_id="$promoted_id"
    }

    valkey-cli() {
      local host="$3" node_role node_id
      shift 5  # --no-auth-warning -h HOST -p PORT
      echo "$host $*" >> "$calls"
      case "$*" in
        "--raw INFO server") sentinel_info "$version" ;;
        "INFO server replication")
          case "$host" in
            vk-1.svc|external.example) node_role="$mock_role"; node_id=id1 ;;
            vk-0.svc) node_role="$peer0_role"; node_id=id0 ;;
            vk-2.svc) node_role="$peer2_role"; node_id=id2 ;;
            vk-10.svc) node_role=master; node_id=id10 ;;
            *) return 1 ;;
          esac
          [ -n "$node_role" ] || return 1
          printf '# Server\r\nvalkey_version:9.2.2\r\nrun_id:%s\r\n# Replication\r\nrole:%s\r\n' "$node_id" "$node_role"
          ;;
        PING)
          [ "$host" != "offline.svc" ] || return 1
          echo PONG
          ;;
        "SENTINEL masters")
          if [ "$host" = "s-1.svc" ]; then
            printf 'config-epoch\r\n8\r\n'
          else
            printf 'config-epoch\r\n3\r\n'
          fi
          ;;
        "SENTINEL get-master-addr-by-name vk") printf '%s\r\n6379\r\n' "$reported_host" ;;
        "SENTINEL MASTER vk") printf 'name\r\nvk\r\nrunid\r\n%s\r\nflags\r\nmaster\r\n' "$reported_id" ;;
        "SENTINEL FAILOVER vk COORDINATED")
          echo "TLS diagnostic" >&2
          printf '%s\r\n' "$failover_reply"
          return "$failover_rc" ;;
        "SENTINEL FAILOVER vk")
          echo "TLS diagnostic" >&2
          printf '%s\r\n' "$legacy_reply"
          return "$legacy_rc" ;;
        *) return 1 ;;
      esac
    }

    Context "without a Sentinel component"
      It "L1 rejects a missing leaving FQDN"
        KB_LEAVE_MEMBER_POD_FQDN=""
        When call member_leave_main
        The status should eq 1
        The stderr should include "KB_LEAVE_MEMBER_POD_FQDN"
        The contents of file "$calls" should eq ""
      End

      It "L2 accepts a confirmed replica without querying peers"
        mock_role=slave
        When call member_leave_main
        The status should be success
        The stdout should include "role: slave"
        The contents of file "$calls" should eq "vk-1.svc INFO server replication"
      End

      It "L3 refuses a primary even if another peer also reports master"
        mock_role=master
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should include "master"
        The contents of file "$calls" should eq "vk-1.svc INFO server replication"
      End

      It "L4 accepts replay with an unreachable member and one surviving primary"
        When call member_leave_main
        The status should be success
        The stdout should include "role: unknown"
        The value "$(grep -c '^vk-1.svc INFO' "$calls")" should eq 1
        The contents of file "$calls" should include "vk-2.svc INFO server replication"
      End

      It "L4 clears the previous primary's role before probing an unreachable peer"
        peer2_role=""
        When call member_leave_main
        The status should be success
        The stdout should include "role: unknown"
        The contents of file "$calls" should include "vk-2.svc INFO server replication"
      End

      It "L5 refuses replicas and unreachable peers without a primary"
        peer0_role=slave
        peer2_role=""
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "no surviving master"
      End

      It "L6 refuses multiple surviving primaries"
        peer2_role=master
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "multiple surviving masters"
      End

      It "L7 refuses a list with only the leaving member"
        VALKEY_POD_FQDN_LIST="$KB_LEAVE_MEMBER_POD_FQDN"
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "no surviving member"
      End

      It "L8 derives the name from FQDN and keeps vk-10 when vk-1 leaves"
        unset KB_LEAVE_MEMBER_POD_NAME
        VALKEY_POD_FQDN_LIST="vk-1.svc,vk-10.svc"
        When call member_leave_main
        The status should be success
        The stdout should include "role: unknown"
        The contents of file "$calls" should include "vk-10.svc INFO server replication"
        The value "$(grep -c '^vk-1.svc INFO' "$calls")" should eq 1
      End

      It "L8b refuses an empty member list"
        VALKEY_POD_FQDN_LIST=""
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "no surviving member"
      End
    End

    Context "with a Sentinel component"
      setup_sentinel() {
        SENTINEL_COMPONENT_NAME=sentinel
        SENTINEL_POD_FQDN_LIST="s-0.svc,s-1.svc"
      }
      Before "setup_sentinel"

      It "L9 rejects a missing leaving FQDN"
        KB_LEAVE_MEMBER_POD_FQDN=""
        When call member_leave_main
        The status should eq 1
        The stderr should include "KB_LEAVE_MEMBER_POD_FQDN"
        The contents of file "$calls" should eq ""
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.1.0
        It "L10 accepts a replica without failover ($1)"
          version=$1
          mock_role=slave
          When call member_leave_main
          The status should be success
          The stdout should include "role: slave"
          The contents of file "$calls" should not include "--raw INFO server"
          The contents of file "$calls" should not include "FAILOVER"
          The contents of file "$calls" should not include "SENTINEL RESET"
        End
      End

      It "L11 fails over through the newest Sentinel and verifies the promoted member"
        mock_role=master
        When call member_leave_main
        The status should be success
        The stdout should include "role: master"
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
        The contents of file "$calls" should include "vk-0.svc INFO server replication"
        The contents of file "$calls" should not include "SENTINEL RESET"
        The value "$(grep -c '^sleep 3$' "$calls")" should eq 1
      End

      Context "with a fixed Sentinel version"
        Parameters:value 9.0.5 9.0.9 9.1.1 9.1.5 9.2.2 10.0.0
        It "dispatches once in coordinated mode for Sentinel $1"
          version=$1
          mock_role=master
          When call member_leave_main
          The status should be success
          The stdout should include "New primary verified."
          The stderr should eq ""
          The value "$(grep -E ' --raw INFO server| SENTINEL FAILOVER |^sleep' "$calls")" should eq $'s-1.svc --raw INFO server\ns-1.svc SENTINEL FAILOVER vk COORDINATED\nsleep 3'
          The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 2
        End
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.0.1 9.0.4 9.1.0 8.0.9 8.1.3 8.1.8 missing redis-only 9.1.0-rc1 9.0.5-rc1 dev
        It "dispatches once in legacy mode for Sentinel $1"
          version=$1
          mock_role=master
          When call member_leave_main
          The status should be success
          The stdout should include "New primary verified."
          The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
          The value "$(grep -E ' --raw INFO server| SENTINEL FAILOVER |^sleep' "$calls")" should eq $'s-1.svc --raw INFO server\ns-1.svc SENTINEL FAILOVER vk\nsleep 3'
          The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 2
        End
      End

      Context "with a failed Sentinel probe"
        Parameters:value timeout partial denied empty duplicate
        It "refuses failover on a failed INFO server ($1) from the newest Sentinel"
          version=$1
          mock_role=master
          When call member_leave_main
          The status should eq 1
          The stdout should include "role: master"
          The stderr should eq "ERROR: SENTINEL INFO server failed on s-1.svc — refusing SENTINEL FAILOVER."
          The value "$(grep -- '--raw INFO server' "$calls")" should eq "s-1.svc --raw INFO server"
          The contents of file "$calls" should not include "FAILOVER"
        End
      End

      It "limits the production version probe to five seconds"
        ut_mode=false
        mock_role=master
        timeout() {
          echo "timeout $*" >> "$calls"
          return 124
        }
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should eq "ERROR: SENTINEL INFO server failed on s-1.svc — refusing SENTINEL FAILOVER."
        The contents of file "$calls" should end with "timeout 5 valkey-cli --no-auth-warning -h s-1.svc -p 26379 --raw INFO server"
        The contents of file "$calls" should not include "FAILOVER"
      End

      It "L12 stops after ten three-second polls if the leaving master remains"
        mock_role=master
        promoted_host=vk-1.svc
        promoted_id=id1
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should include "30s"
        The value "$(grep -c '^sleep 3$' "$calls")" should eq 10
        The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 11
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
      End

      It "L12 rejects an address change without a matching surviving master"
        mock_role=master
        promoted_id=stale
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should include "30s"
        The value "$(grep -c '^sleep 3$' "$calls")" should eq 10
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
      End

      It "L13 triggers failover on a matching IP even when the leaving role is unknown"
        reported_host=10.0.0.1
        reported_id=""
        When call member_leave_main
        The status should be success
        The stdout should include "role: unknown"
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
        The contents of file "$calls" should include "vk-0.svc INFO server replication"
      End

      It "L14 accepts an unreachable member after verifying the surviving primary by run ID"
        reported_host=lb.example
        reported_id=id0
        When call member_leave_main
        The status should be success
        The stdout should include "role: unknown"
        The contents of file "$calls" should include "vk-0.svc INFO server replication"
        The contents of file "$calls" should not include "FAILOVER"
      End

      It "L15 refuses a run ID belonging to a replica"
        reported_host=vk-2.svc
        reported_id=id2
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "cannot verify"
        The contents of file "$calls" should not include "FAILOVER"
      End

      It "L15 refuses an empty run ID for a different address"
        reported_host=vk-0.svc
        reported_id=""
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "cannot verify"
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.1.0
        It "L15b skips failover when switchover already selected a verified primary ($1)"
          version=$1
          mock_role=master
          reported_host=vk-10.svc
          reported_id=id10
          VALKEY_POD_FQDN_LIST="vk-1.svc,vk-10.svc"
          When call member_leave_main
          The status should be success
          The stdout should include "role: master"
          The contents of file "$calls" should include "vk-10.svc INFO server replication"
          The contents of file "$calls" should not include "--raw INFO server"
          The contents of file "$calls" should not include "FAILOVER"
        End
      End

      It "L15c detects the leaving master by run ID behind an advertised address"
        mock_role=master
        reported_host=external.example
        When call member_leave_main
        The status should be success
        The stdout should include "role: master"
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
        The value "$(grep -c '^vk-1.svc INFO' "$calls")" should eq 1
      End

      It "L15d rejects a reachable alias of the leaving master with no matching survivor"
        mock_role=master
        reported_host=external.example
        reported_id=unmatched
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should include "cannot verify"
        The contents of file "$calls" should not include "external.example INFO"
      End

      It "L16 refuses a nil address even when a run ID matches a peer"
        reported_host="(nil)"
        reported_id=id0
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "cannot verify"
      End

      It "L17 refuses an unknown role without consulting survivors when Sentinel is down"
        SENTINEL_POD_FQDN_LIST="offline.svc"
        verify_surviving_primary() { echo "verify_surviving_primary" >> "$calls"; }
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "no reachable Sentinel"
        The contents of file "$calls" should not include "verify_surviving_primary"
        The contents of file "$calls" should not include "vk-0.svc INFO"
      End

      It "L17 treats an empty Sentinel list as unreachable when the component exists"
        SENTINEL_POD_FQDN_LIST=""
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: unknown"
        The stderr should include "no reachable Sentinel"
        The contents of file "$calls" should eq "vk-1.svc INFO server replication"
      End

      It "L17 still permits a confirmed replica when Sentinel is down"
        mock_role=slave
        SENTINEL_POD_FQDN_LIST="offline.svc"
        When call member_leave_main
        The status should be success
        The stdout should include "role: slave"
        The contents of file "$calls" should not include "FAILOVER"
      End

      Context "when valkey-cli returns a protocol error with exit status zero"
        Parameters:value "ERR wrong number of arguments" "ERR no suitable replica" INPROG NOGOODPRIMARY NOGOODSLAVE "" "OK extra"
        It "L18 stops immediately on a rejected failover identified by pod name ('$1')"
          unset KB_LEAVE_MEMBER_POD_NAME
          mock_role=master
          reported_id=""
          failover_reply=$1
          When call member_leave_main
          The status should eq 1
          The stdout should include "role: master"
          The stderr should eq "ERROR: SENTINEL FAILOVER rejected — $failover_reply"
          The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
          The contents of file "$calls" should not include "sleep"
          The value "$(grep -c 'get-master-addr-by-name' "$calls")" should eq 1
          The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 1
        End
      End

      It "L18b rejects partial output on CLI failure without fallback or confirmation"
        mock_role=master
        failover_reply="ERR wrong number of arguments"
        failover_rc=1
        When call member_leave_main
        The status should eq 1
        The stdout should include "role: master"
        The stderr should eq "ERROR: SENTINEL FAILOVER command failed."
        The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk COORDINATED"
        The contents of file "$calls" should not include "sleep"
        The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 1
      End

      Context "when plain FAILOVER fails"
        Parameters
          INPROG 0 "rejected — INPROG"
          OK 1 "command failed."
        End
        It "L18c does not confirm a failed legacy command ($1, exit $2)"
          mock_role=master
          version=8.1.3
          legacy_reply=$1
          legacy_rc=$2
          When call member_leave_main
          The status should eq 1
          The stdout should include "role: master"
          The stderr should eq "ERROR: SENTINEL FAILOVER $3"
          The value "$(grep 'SENTINEL FAILOVER' "$calls")" should eq "s-1.svc SENTINEL FAILOVER vk"
          The contents of file "$calls" should not include "sleep"
          The value "$(grep -c 'SENTINEL MASTER vk' "$calls")" should eq 1
        End
      End
    End
  End
End
