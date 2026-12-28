# shellcheck shell=bash
# ShellSpec invokes hooks and CLI mocks indirectly.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "valkey_switchover_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# shellcheck source=/dev/null
source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Valkey Switchover Bash Script Tests"
  Include $common_library_file
  Include ../scripts/switchover.sh

  init() {
    ut_mode="true"
    export SERVICE_PORT="6379"
    export COMPONENT_REPLICAS="3"
    export KB_SWITCHOVER_ROLE="primary"
  }
  BeforeAll "init"

  cleanup() {
    rm -f "${common_library_file}"
    unset SERVICE_PORT
    unset COMPONENT_REPLICAS
    unset KB_SWITCHOVER_ROLE
  }
  AfterAll "cleanup"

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

  Describe "parse_sentinel_failover_mode()"
    Context "with a protocol error"
      Parameters:value "(error) unknown" ERR -NOAUTH NOPERM -LOADING BUSY MASTERDOWN
      It "rejects an error even with a valid version ($1)"
        When call parse_sentinel_failover_mode $'valkey_version:9.2.2\r\n'"$1"
        The status should eq 1
        The stdout should eq ""
      End
    End

    It "rejects a response with no server marker"
      When call parse_sentinel_failover_mode "unexpected reply"
      The status should eq 1
      The stdout should eq ""
    End
  End

  Describe "get_role()"
    Context "when valkey-cli returns master"
      setup() {
        export VALKEY_DEFAULT_PASSWORD=""
      }
      Before "setup"

      It "returns 'master'"
        valkey-cli() {
          printf "# Replication\r\nrole:master\r\nconnected_slaves:1\r\n"
        }
        When call get_role "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should eq "master"
      End
    End

    Context "when valkey-cli returns slave"
      It "returns 'slave'"
        valkey-cli() {
          printf "# Replication\r\nrole:slave\r\nmaster_host:valkey-0\r\n"
        }
        When call get_role "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stdout should eq "slave"
      End
    End

    Context "when connection fails"
      It "discards partial output and propagates the CLI failure"
        valkey-cli() {
          printf 'role:master\r\n'
          return 124
        }
        When call get_role "unreachable-host"
        The status should be failure
        The stdout should eq ""
      End
    End
  End

  Describe "build_cli()"
    _build_cli_as_string() {
      build_cli "$@"
      # shellcheck disable=SC2154  # set by the included build_cli
      printf '%s\n' "${_cli[*]}"
    }

    Context "when no password and no TLS args are set"
      setup() {
        export VALKEY_DEFAULT_PASSWORD=""
        export VALKEY_CLI_TLS_ARGS=""
      }
      Before "setup"

      teardown() {
        unset VALKEY_DEFAULT_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
      }
      After "teardown"

      It "returns basic valkey-cli command without -a or TLS flags"
        When call _build_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "valkey-cli"
        The stdout should include "-h valkey-0.headless.default.svc.cluster.local"
        The stdout should include "-p 6379"
        The stdout should not include " -a "
      End
    End

    Context "when VALKEY_DEFAULT_PASSWORD is set"
      setup() {
        export VALKEY_DEFAULT_PASSWORD="s3cr3t"
        export VALKEY_CLI_TLS_ARGS=""
      }
      Before "setup"

      teardown() {
        unset VALKEY_DEFAULT_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
      }
      After "teardown"

      It "appends -a <password> to the command"
        When call _build_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include " -a s3cr3t"
      End
    End

    Context "when VALKEY_CLI_TLS_ARGS is set"
      setup() {
        export VALKEY_DEFAULT_PASSWORD=""
        export VALKEY_CLI_TLS_ARGS="--tls --cacert /tls/ca.crt"
      }
      Before "setup"

      teardown() {
        unset VALKEY_DEFAULT_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
      }
      After "teardown"

      It "appends TLS args to the command"
        When call _build_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "--tls"
        The stdout should include "--cacert /tls/ca.crt"
        The stdout should not include " -a "
      End
    End

    Context "when both VALKEY_DEFAULT_PASSWORD and VALKEY_CLI_TLS_ARGS are set"
      setup() {
        export VALKEY_DEFAULT_PASSWORD="s3cr3t"
        export VALKEY_CLI_TLS_ARGS="--tls --cacert /tls/ca.crt"
      }
      Before "setup"

      teardown() {
        unset VALKEY_DEFAULT_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
      }
      After "teardown"

      It "includes both -a <password> and TLS args"
        When call _build_cli_as_string "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include " -a s3cr3t"
        The stdout should include "--tls"
        The stdout should include "--cacert /tls/ca.crt"
      End
    End
  End

  Describe "sentinel_cli_for()"
    _sentinel_cli_for_as_string() {
      sentinel_cli_for "$@"
      printf '%s\n' "${_sentinel_cli[*]}"
    }

    Context "when no sentinel password and no TLS args"
      setup() {
        export SENTINEL_PASSWORD=""
        export VALKEY_CLI_TLS_ARGS=""
        export SENTINEL_SERVICE_PORT="26379"
      }
      Before "setup"

      teardown() {
        unset SENTINEL_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "returns valkey-cli command targeting sentinel port 26379 without -a"
        When call _sentinel_cli_for_as_string "sentinel-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "-h sentinel-0.headless.default.svc.cluster.local"
        The stdout should include "-p 26379"
        The stdout should not include " -a "
      End
    End

    Context "when SENTINEL_PASSWORD is set"
      setup() {
        export SENTINEL_PASSWORD="sentinelpass"
        export VALKEY_CLI_TLS_ARGS=""
        export SENTINEL_SERVICE_PORT="26379"
      }
      Before "setup"

      teardown() {
        unset SENTINEL_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "appends -a <sentinel-password> to the command"
        When call _sentinel_cli_for_as_string "sentinel-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include " -a sentinelpass"
      End
    End

    Context "when SENTINEL_SERVICE_PORT is set to a custom value"
      setup() {
        export SENTINEL_PASSWORD=""
        export VALKEY_CLI_TLS_ARGS=""
        export SENTINEL_SERVICE_PORT="36379"
      }
      Before "setup"

      teardown() {
        unset SENTINEL_PASSWORD
        unset VALKEY_CLI_TLS_ARGS
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "uses the custom port instead of the default 26379"
        When call _sentinel_cli_for_as_string "sentinel-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "-p 36379"
        The stdout should not include "-p 26379"
      End
    End
  End


  Describe "execute_sentinel_failover()"
    Context "when selecting the failover mode"
      setup_failover() {
        VALKEY_COMPONENT_NAME=vk
        SENTINEL_POD_FQDN_LIST=s0,s1
        unset VALKEY_CLI_TLS_ARGS SENTINEL_PASSWORD
        calls="${SHELLSPEC_TMPBASE}/failover-commands"
        : > "$calls"
        first_reply=OK
        version=9.2.2
        legacy_reply=OK
        legacy_rc=0
      }
      Before "setup_failover"

      run_with_timeout() {
        local host="$4"
        shift 6 # valkey-cli --no-auth-warning -h HOST -p PORT
        echo "$host $*" >> "$calls"
        echo "TLS diagnostic" >&2
        case "$host $*" in
          "s0 --raw INFO server") sentinel_info "$version" ;;
          "s1 --raw INFO server") sentinel_info 9.2.2 ;;
          "s0 SENTINEL FAILOVER vk COORDINATED")
            [ "$first_reply" != offline ] || return 1
            printf '%s\r\n' "$first_reply" ;;
          "s0 SENTINEL FAILOVER vk")
            printf '%s\r\n' "$legacy_reply"
            return "$legacy_rc" ;;
          "s1 SENTINEL FAILOVER vk COORDINATED") echo OK ;;
          *) return 1 ;;
        esac
      }

      Context "with a fixed Sentinel version"
        Parameters:value 9.0.5 9.0.9 9.1.1 9.1.5 9.2.2 10.0.0
        It "dispatches once in coordinated mode for Sentinel $1"
          version=$1
          When call execute_sentinel_failover
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
          The stderr should eq ""
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.0.1 9.0.4 9.1.0 8.0.9 8.1.3 8.1.8 missing redis-only 9.1.0-rc1 9.0.5-rc1 dev
        It "dispatches once in legacy mode for Sentinel $1"
          version=$1
          When call execute_sentinel_failover
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s0 (mode=legacy)"
          The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
        End
      End

      Context "with a failed Sentinel probe"
        Parameters:value timeout partial denied empty duplicate
        It "skips a failed INFO server ($1) without dispatching to s0"
          version=$1
          When call execute_sentinel_failover
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      It "fails without dispatch if no Sentinel can be classified"
        version=denied
        SENTINEL_POD_FQDN_LIST=s0
        When call execute_sentinel_failover
        The status should eq 1
        The stderr should eq "ERROR: all Sentinel FAILOVER attempts failed"
        The contents of file "$calls" should eq "s0 --raw INFO server"
      End

      It "does not retry a rejected legacy command"
        version=8.1.8
        legacy_reply="ERR wrong number of arguments"
        When call execute_sentinel_failover s0
        The status should eq 1
        The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $legacy_reply"
        The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
      End

      It "tries the next Sentinel in coordinated mode after an explicit legacy rejection"
        version=8.1.8
        legacy_reply=-NOGOODSLAVE
        When call execute_sentinel_failover
        The status should be success
        The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $legacy_reply"
        The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
        The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
      End

      Context "when the legacy outcome is unknown"
        Parameters
          OK 124 "returned no reply (exit 124)"
          INPROG 0 "failover already in progress"
        End
        It "stops after the plain command on the same Sentinel ($1, exit $2)"
          version=8.1.8
          legacy_reply=$1
          legacy_rc=$2
          When call execute_sentinel_failover
          The status should eq 2
          The stderr should include "$3"
          The stderr should not include "mode=legacy"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
        End
      End

      Context "when the first Sentinel rejects the command"
        Parameters:value "ERR wrong number of arguments" -NOGOODPRIMARY -NOGOODSLAVE ""
        It "fails on the selected Sentinel without falling back for '$1'"
          first_reply=$1
          When call execute_sentinel_failover s0
          The status should eq 1
          The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $first_reply"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End

        It "tries the next Sentinel in coordinated mode for '$1' without a target"
          first_reply=$1
          When call execute_sentinel_failover
          The status should be success
          The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $first_reply"
          The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "when the coordinated outcome is unknown"
        Parameters
          "-INPROG" "failover already in progress"
          offline "returned no reply (exit 1)"
        End
        It "stops on the selected Sentinel without falling back for '$1'"
          first_reply=$1
          When call execute_sentinel_failover s0
          The status should eq 2
          The stderr should include "$2"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End

        It "does not fall back or try another Sentinel for '$1' without a target"
          first_reply=$1
          When call execute_sentinel_failover
          The status should eq 2
          The stderr should include "$2"
          The contents of file "$calls" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End
      End
    End

    Context "when first Sentinel accepts the failover"
      setup() {
        export VALKEY_COMPONENT_NAME="mycluster-valkey"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local,sentinel-1.headless.default.svc.cluster.local"
        export SENTINEL_SERVICE_PORT="26379"
      }
      Before "setup"

      teardown() {
        unset VALKEY_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "returns success"
        valkey-cli() {
          if [[ "$*" == *" --raw INFO server" ]]; then sentinel_info 9.2.2; else echo "OK"; fi
        }
        When call execute_sentinel_failover
        The status should be success
        The stdout should include "FAILOVER accepted"
      End
    End

    Context "when all Sentinels reject the failover"
      setup() {
        export VALKEY_COMPONENT_NAME="mycluster-valkey"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local"
        export SENTINEL_SERVICE_PORT="26379"
      }
      Before "setup"

      teardown() {
        unset VALKEY_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "returns failure"
        valkey-cli() {
          if [[ "$*" == *" --raw INFO server" ]]; then sentinel_info 9.2.2; else echo "(error) ERR No such master with that name"; fi
        }
        When call execute_sentinel_failover
        The status should be failure
        The stderr should include "all Sentinel FAILOVER attempts failed"
      End
    End

    Context "when the first Sentinel does not acknowledge FAILOVER"
      setup() {
        export VALKEY_COMPONENT_NAME="mycluster-valkey"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local,sentinel-1.headless.default.svc.cluster.local"
        export SENTINEL_SERVICE_PORT="26379"
        calls="${SHELLSPEC_TMPBASE}/sentinel-calls"
        : > "$calls"
      }
      Before "setup"

      teardown() {
        unset VALKEY_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      valkey-cli() {
        echo "$*" >> "$calls"
        case "$*" in
          *"sentinel-0."*" --raw INFO server") [ "$scenario" != unreachable ] || return 1; sentinel_info 9.2.2 ;;
          *"sentinel-0."*" SENTINEL FAILOVER "*)
            [ "$scenario" != timeout ] || return 124
            echo "NOGOODSLAVE No suitable replica to promote" ;;
          *"sentinel-1."*" --raw INFO server") sentinel_info 9.2.2 ;;
          *"sentinel-1."*" SENTINEL FAILOVER "*) echo OK ;;
          *) return 1 ;;
        esac
      }

      It "skips a failed --raw INFO server and returns success from the second Sentinel"
        scenario=unreachable
        When call execute_sentinel_failover
        The status should be success
        The stdout should include "FAILOVER accepted by sentinel-1"
        The contents of file "$calls" should include "sentinel-0.headless.default.svc.cluster.local -p 26379 --raw INFO server"
        The contents of file "$calls" should not include "sentinel-0.headless.default.svc.cluster.local -p 26379 SENTINEL FAILOVER"
      End

      It "stops after a successful --raw INFO server and a timed-out FAILOVER"
        scenario=timeout
        When call execute_sentinel_failover
        The status should eq 2
        The stderr should include "outcome unknown"
        The contents of file "$calls" should include "sentinel-0.headless.default.svc.cluster.local -p 26379 --raw INFO server"
        The contents of file "$calls" should end with "sentinel-0.headless.default.svc.cluster.local -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED"
        The contents of file "$calls" should not include "sentinel-1"
      End

      It "tries the second Sentinel after an explicit rejection"
        scenario=reject
        When call execute_sentinel_failover
        The status should be success
        The stderr should include "rejected by sentinel-0.headless.default.svc.cluster.local: NOGOODSLAVE No suitable replica to promote"
        The stdout should include "FAILOVER accepted by sentinel-1"
      End
    End

    Context "when Sentinel returns OK\\r (TLS carriage-return)"
      setup() {
        export VALKEY_COMPONENT_NAME="mycluster-valkey"
        export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local"
        export SENTINEL_SERVICE_PORT="26379"
      }
      Before "setup"

      teardown() {
        unset VALKEY_COMPONENT_NAME
        unset SENTINEL_POD_FQDN_LIST
        unset SENTINEL_SERVICE_PORT
      }
      After "teardown"

      It "strips \\r and returns success"
        valkey-cli() {
          if [[ "$*" == *" --raw INFO server" ]]; then sentinel_info 9.2.2; else printf "OK\r"; fi
        }
        When call execute_sentinel_failover
        The status should be success
        The stdout should include "FAILOVER accepted"
      End
    End
  End

  Describe "switchover_with_sentinel() — candidate role pre-check"
    get_run_id() { echo "cafe"; }
    get_replica_priority() { echo "100"; }

    setup() {
      export VALKEY_COMPONENT_NAME="mycluster-valkey"
      export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local"
      export SENTINEL_SERVICE_PORT="26379"
      export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local"
      export KB_SWITCHOVER_CURRENT_FQDN="valkey-0.headless.default.svc.cluster.local"
    }
    Before "setup"

    teardown() {
      unset VALKEY_COMPONENT_NAME
      unset SENTINEL_POD_FQDN_LIST
      unset SENTINEL_SERVICE_PORT
      unset VALKEY_POD_FQDN_LIST
      unset KB_SWITCHOVER_CURRENT_FQDN
    }
    After "teardown"

    Context "when the candidate is already master"
      setup_idempotent() {
        unset SECONDS
        SECONDS=0
        candidate=valkey-1.headless.default.svc.cluster.local
        old_role=master
        calls="${SHELLSPEC_TMPBASE}/idempotent-calls"
        : > "$calls"
      }
      Before "setup_idempotent"

      valkey-cli() {
        case "$3" in
          valkey-1.*) printf 'role:master\n' ;;
          valkey-0.*) printf 'role:%s\n' "$old_role" ;;
          *) return 1 ;;
        esac
      }
      sleep_when_ut_mode_false() {
        SECONDS=$((SECONDS + $1))
        old_role=slave
      }
      execute_sentinel_failover() { echo failover >> "$calls"; }
      set_replica_priority() { echo bias >> "$calls"; }
      restore_replica_priorities() { echo restore >> "$calls"; }

      It "waits for the old primary to step down without another failover or priority changes"
        When call switchover_with_sentinel "$candidate"
        The status should be success
        The stderr should include "already master"
        The stderr should include "idempotent"
        The stdout should eq "Waiting for old primary $KB_SWITCHOVER_CURRENT_FQDN to step down"$'\n'"New primary confirmed: $candidate"
        The variable SECONDS should eq 3
        The contents of file "$calls" should eq ""
      End

      It "times out when the old primary stays master"
        get_role() { echo master; }
        sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
        When call switchover_with_sentinel "$candidate"
        The status should eq 1
        The stderr should include "could not confirm new primary within 300s"
        The stdout should include "Waiting for old primary"
        The stdout should not include "New primary confirmed"
        The variable SECONDS should eq 300
        The contents of file "$calls" should eq ""
      End

      Context "without a distinct old primary"
        Parameters:value "" valkey-1.other.svc
        It "returns immediately when the current FQDN is empty or the same pod ('$1')"
          KB_SWITCHOVER_CURRENT_FQDN=$1
          wait_for_new_master() { echo verify >> "$calls"; }
          When call switchover_with_sentinel "$candidate"
          The status should be success
          The stderr should include "idempotent"
          The contents of file "$calls" should eq ""
        End
      End

      It "passes the final check's exit status through unchanged"
        wait_for_new_master() { echo "verify $*" >> "$calls"; return 17; }
        When call switchover_with_sentinel "$candidate"
        The status should eq 17
        The stderr should not include "returning success"
        The contents of file "$calls" should eq "verify $candidate $KB_SWITCHOVER_CURRENT_FQDN"
      End
    End

    Context "when wait_and_execute_targeted_failover times out — priorities are restored before aborting"
      It "restores all replica priorities to 100 and returns failure without calling execute_sentinel_failover"
        get_role() { echo "slave"; }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 1; }
        execute_sentinel_failover() { echo "SHOULD_NOT_BE_CALLED"; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stdout should include "SET_PRIO:valkey-0.headless.default.svc.cluster.local:100"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:100"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
      End
    End

    Context "when fresh scale-out candidate is absent from stale VALKEY_POD_FQDN_LIST"
      It "still biases and restores the requested candidate"
        export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local"
        get_role() { echo "slave"; }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 1; }
        execute_sentinel_failover() { echo "SHOULD_NOT_BE_CALLED"; }
        When call switchover_with_sentinel "valkey-3.headless.default.svc.cluster.local"
        The status should be failure
        The stdout should include "SET_PRIO:valkey-3.headless.default.svc.cluster.local:1"
        The stdout should include "SET_PRIO:valkey-3.headless.default.svc.cluster.local:100"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
      End
    End

    Context "when candidate role is unknown (get_role returns empty — transient network issue)"
      It "fails closed and does not call Sentinel"
        get_role() { echo ""; }
        execute_sentinel_failover() { echo "SHOULD_NOT_BE_CALLED"; return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stderr should include "ERROR"
        The stderr should include "could not determine role"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
      End
    End

    Context "when priority normalization fails before targeted FAILOVER"
      It "restores priorities and does not call Sentinel"
        get_role() { echo "slave"; }
        set_replica_priority() {
          echo "SET_PRIO:${1}:${2}"
          [ "${1%%.*}" = "valkey-2" ] && return 1
          return 0
        }
        execute_sentinel_failover() { echo "SHOULD_NOT_BE_CALLED"; return 0; }
        export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local,valkey-2.headless.default.svc.cluster.local"
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stdout should include "SET_PRIO:valkey-2.headless.default.svc.cluster.local:100"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:100"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
        The stderr should include "failed to normalize priority"
      End
    End

    Context "when candidate role is 'slave' (normal path)"
      It "proceeds to call Sentinel without warnings"
        get_role() { echo "slave"; }
        set_replica_priority() { return 0; }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "Biasing"
        The stderr should eq ""
      End
    End

    Context "when get_role returns empty on first try but slave on second (transient — retry succeeds)"
      It "proceeds without the unknown-role warning"
        _get_role_calls_file="${SHELLSPEC_TMPBASE}/get-role-calls"
        printf '0' > "${_get_role_calls_file}"
        get_role() {
          local calls
          calls=$(cat "${_get_role_calls_file}")
          calls=$((calls + 1))
          printf '%s' "${calls}" > "${_get_role_calls_file}"
          [ "${calls}" -ge 2 ] && echo "slave" || echo ""
        }
        set_replica_priority() { return 0; }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "Biasing"
        The stderr should not include "WARNING"
      End
    End

    Context "when candidate role is an unexpected value (e.g. 'connecting') — neither master nor slave"
      It "aborts with an ERROR and does not call execute_sentinel_failover"
        get_role() { echo "connecting"; }
        execute_sentinel_failover() { echo "SHOULD_NOT_BE_CALLED"; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stderr should include "ERROR"
        The stderr should include "expected 'slave'"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
      End
    End

    Context "when FAILOVER accepted but wrong candidate becomes master — priority restore deferred until after confirmation"
      It "restores priorities only after wait_for_new_master (not before), and returns failure"
        restore_order=""
        get_role() { echo "slave"; }
        set_replica_priority() {
          # Record calls: tag 'during' only if wait_for_new_master has NOT run yet
          if [ -z "${wfnm_done:-}" ]; then
            restore_order="${restore_order}bias:"
          else
            restore_order="${restore_order}restore:"
          fi
          echo "SET_PRIO:${1}:${2}"
          return 0
        }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() {
          wfnm_done=1
          restore_order="${restore_order}wfnm:"
          return 1
        }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stdout should include "Biasing"
        # wfnm must appear before 'restore' in the ordering string
        The variable restore_order should include "wfnm:restore:"
        The variable restore_order should not include "restore:wfnm:"
      End
    End
  End


  It "reads /proc/uptime in centiseconds with monotonic_cs"
    Skip if "/proc/uptime is unavailable" [ ! -e /proc/uptime ]
    check_uptime() {
      uptime_cs=$(monotonic_cs) || return 1
      [[ $uptime_cs =~ ^[0-9]+$ ]] || return 1
      awk -v cs="$uptime_cs" '{ delta = $1 * 100 - cs; exit !(delta > -500 && delta < 500) }' /proc/uptime
    }
    When call check_uptime
    The status should be success
    if [ -n "${uptime_cs:-}" ]; then
      echo "Valkey switchover: checked monotonic_cs ($uptime_cs cs) against /proc/uptime"
    fi
  End

  Describe "targeted switchover with Sentinel snapshots"
    setup_snapshot() {
      VALKEY_COMPONENT_NAME=vk
      SENTINEL_POD_FQDN_LIST=s0
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-10.svc
      KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
      VALKEY_CLI_TLS_ARGS=""
      SENTINEL_PASSWORD=""
      VALKEY_DEFAULT_PASSWORD=""
      calls="${SHELLSPEC_TMPBASE}/switchover-calls"
      sends="${SHELLSPEC_TMPBASE}/switchover-sends"
      : > "$calls"
      : > "$sends"
      clock_cs="${SHELLSPEC_TMPBASE}/switchover-clock"
      clock_reads="${SHELLSPEC_TMPBASE}/switchover-clock-reads"
      echo 0 > "$clock_cs"
      echo 0 > "$clock_reads"
      version=9.2.2
      fail_clock_read=0
      scenario=""
      unset override
      peer_original=37
      master_reply=$'name\nvk\nflags\nmaster\nnum-slaves\n2\ndown-after-milliseconds\n20000'
      # Advertised address, reordered fields and similar runids. A name or
      # prefix match would identify the wrong replica.
      target=$'name\n10.0.0.2:31111\nslave-priority\n1\nflags\nslave\nlast-ping-reply\n5\nrunid\ncafe\nmaster-link-status\nok\ninfo-refresh\n19999\nlast-ok-ping-reply\n6'
      peer=$'name\nvk-10.svc:6379\nrunid\ncafe1\nflags\nslave\ninfo-refresh\n42\nlast-ok-ping-reply\n4\nlast-ping-reply\n3\nmaster-link-status\nok\nslave-priority\n100'
    }
    Before "setup_snapshot"

    # CLI calls and clock reads run in separate command substitutions.
    advance_clock() { echo "$(( $(<"$clock_cs") + $1 ))" > "$clock_cs"; }
    monotonic_cs() {
      local reads
      reads=$(( $(<"$clock_reads") + 1 ))
      echo "$reads" > "$clock_reads"
      [ "$reads" -ne "$fail_clock_read" ] || return 1
      echo "$(<"$clock_cs")"
    }

    # Keep the real CLI builders and parsers, and log across command substitutions.
    valkey-cli() {
      local host="" reply=""
      if [ -n "$VALKEY_CLI_TLS_ARGS" ]; then
        [[ "$*" == *"--tls --cacert /tls/ca.crt"* ]] || return 1
        case "$*" in
          *" -p 26379 "*) [[ "$*" == *"-a sentinelpass"* ]] || return 1 ;;
          *) [[ "$*" == *"-a valkeypass"* ]] || return 1 ;;
        esac
      fi
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -h) host=$2; shift 2 ;;
          -a|-p|--cacert) shift 2 ;;
          --no-auth-warning|--tls) shift ;;
          *) break ;;
        esac
      done
      echo "$host $*" >> "$calls"
      case "$host $*" in
        "vk-1.svc --raw INFO replication") echo "role:slave" ;;
        "vk-1.svc --raw INFO server")
          case "$scenario" in
            slow-first|slow-always|at-limit)
              if grep -q REPLICAS "$calls"; then advance_clock 80; fi ;;
            invalid-id) echo 'run_id:not-hex'; return ;;
            failed-id) echo 'run_id:cafe'; return 124 ;;
            protocol-error) printf 'NOAUTH Authentication required.\nrun_id:cafe\n'; return ;;
            retry-id) if [ "$(grep -c '^vk-1.svc --raw INFO server' "$calls")" -lt 3 ]; then return 124; fi ;;
            retry-before-send)
              if grep -q REPLICAS "$calls"; then return 124; fi ;;
            restarted) echo 'run_id:beef'; return ;;
            restart-before-send)
              if grep -q REPLICAS "$calls"; then echo 'run_id:beef'; return; fi ;;
          esac
          printf '# Server\r\nvalkey_version:9.2.2\r\nrun_id:cafe\r\n'
          ;;
        "vk-0.svc --raw CONFIG GET replica-priority")
          [ "$scenario" != missing-current ] || return 1
          printf 'replica-priority\n42\n'
          ;;
        "vk-1.svc --raw CONFIG GET replica-priority")
          if grep -q 'vk-1.svc CONFIG SET' "$calls"; then
            case "$scenario" in
              slow-first|slow-always) advance_clock 71 ;;
              slow-snapshot) if [ "$(grep -c REPLICAS "$calls")" -eq 1 ]; then advance_clock 71; fi ;;
              at-limit) advance_clock 70 ;;
            esac
            [ "$scenario" != changed-priority ] || { printf 'replica-priority\n9\n'; return; }
            printf 'replica-priority\r\n1\r\n'
          else
            printf 'replica-priority\r\n25\r\n'
            [ "$scenario" != missing-candidate ] || return 124
          fi
          ;;
        "vk-10.svc --raw CONFIG GET replica-priority")
          [ "$scenario" != deleted ] || return 1
          printf 'replica-priority\n%s\n' "$peer_original"
          ;;
        *" CONFIG SET replica-priority "*)
          printf 'OK\r\n'
          if [ "$scenario" = set-timeout ] && [ "$host $*" = "vk-1.svc CONFIG SET replica-priority 1" ]; then
            return 124
          fi
          if [ "$scenario" = peer-timeout ] && [ "$host $*" = "vk-10.svc CONFIG SET replica-priority 100" ]; then
            return 124
          fi
          ;;
        *" --raw INFO server")
          [ "$host" != dead ] || return 124
          if [ "$scenario" = at-limit ]; then advance_clock 200; fi
          if [ "$host" = s0 ]; then sentinel_info "$version"; else sentinel_info 9.2.2; fi
          ;;
        *" --raw SENTINEL MASTER vk")
          case "$host" in
            s-down) reply="${master_reply/master/s_down,master,disconnected}" ;;
            o-down) reply="${master_reply/master/o_down,master}" ;;
            disconnected) reply="${master_reply/master/master,disconnected}" ;;
            switching) reply="${master_reply/master/$switching_flags}" ;;
            forced) reply="${master_reply/master/master,force_failover}" ;;
            missing-flags) reply="${master_reply/flags$'\n'master$'\n'/}" ;;
            *) reply=$master_reply ;;
          esac
          printf '%s\n' "$reply"
          [ "$scenario" != master-timeout ] || return 124
          ;;
        *" --raw SENTINEL REPLICAS vk")
          if [ "$scenario" = slow-snapshot ] && [ "$host" = s0 ]; then advance_clock 80; fi
          reply="$peer"$'\n'"$target"
          [ "$host" != stale ] || reply="${reply/priority$'\n'1$'\n'flags/priority$'\n'100$'\n'flags}"
          [ "${override+x}" != x ] || reply=$override
          printf '%s\r\n' "${reply//$'\n'/$'\r\n'}"
          [ "$scenario" != replicas-timeout ] || return 124
          ;;
        *" SENTINEL FAILOVER vk COORDINATED")
          echo "$host" >> "$sends"
          [ "$host" != reject ] || { echo "ERR failover in progress"; return; }
          [ "$host" != inprog ] || { printf '%s Failover already in progress\r\n' "$inprog"; return; }
          printf 'OK\r\n'
          [ "$host" != timeout ] || return 124
          ;;
        *" SENTINEL FAILOVER vk")
          echo "$host" >> "$sends"
          echo OK
          ;;
        *) return 1 ;;
      esac
    }

    wait_for_new_master() { echo "verify $*" >> "$calls"; }
    sleep_when_ut_mode_false() {
      echo "sleep $1" >> "$calls"
      case "$scenario" in
        converge) peer="${peer%$'\n'1}"$'\n100'; scenario="" ;;
        slow-first) scenario="" ;;
        recover-probe) version=9.2.2; scenario="" ;;
        slow-always) SECONDS=$((SECONDS + 15)) ;;
        restart) scenario=restarted ;;
        retry-before-send) scenario=changed-priority ;;
        retry-id) ;;
        *) SECONDS=$((SECONDS + 30)) ;;
      esac
    }

    Context "snapshot age before FAILOVER"
      It "fetches a new snapshot after a slow first recheck"
        scenario=slow-first
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The stderr should include "WARNING: snapshot from s0 is 1510ms old; fetching a new one before FAILOVER"
        The value "$(grep -c '^s0 --raw INFO server$' "$calls")" should eq 1
        The value "$(grep -c REPLICAS "$calls")" should eq 2
        The contents of file "$sends" should eq "s0"
      End

      It "counts REPLICAS latency and gives each Sentinel its own budget"
        SENTINEL_POD_FQDN_LIST=s0,stale,ready
        scenario=slow-snapshot
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The stderr should include "snapshot from s0 is 1510ms old"
        The contents of file "$sends" should eq "ready"
      End

      It "restores priorities at the 30s deadline when every recheck is slow"
        scenario=slow-always
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "1510ms old"
        The stderr should include "30s"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should end with $'vk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End

      It "excludes a 2s version probe from the 1500ms snapshot limit"
        scenario=at-limit
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The value "$(grep -c REPLICAS "$calls")" should eq 1
        The contents of file "$sends" should eq "s0"
      End

      Parameters:value 1 2
      It "restores priorities without dispatch if clock read $1 fails"
        fail_clock_read=$1
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "ERROR: could not read the monotonic clock"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should end with $'vk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "targeted failover with a 9.2.2 data node"
      Context "with a fixed Sentinel version"
        Parameters:value 9.0.5 9.0.9 9.1.1 9.1.5 9.2.2 10.0.0
        It "dispatches once in coordinated mode for Sentinel $1"
          version=$1
          When call switchover_with_sentinel vk-1.svc
          The status should be success
          The stdout should include "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
          The stderr should eq ""
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.0.1 9.0.4 9.1.0 8.0.9 8.1.3 8.1.8 missing redis-only 9.1.0-rc1 9.0.5-rc1 dev
        It "dispatches once in legacy mode for Sentinel $1"
          version=$1
          When call switchover_with_sentinel vk-1.svc
          The status should be success
          The stdout should include "Sentinel FAILOVER accepted by s0 (mode=legacy)"
          The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk'
        End
      End

      Context "with a failed Sentinel probe"
        Parameters:value timeout partial denied empty duplicate
        It "skips s0 before taking a snapshot on INFO failure ($1)"
          version=$1
          SENTINEL_POD_FQDN_LIST=s0,s1
          When call switchover_with_sentinel vk-1.svc
          The status should be success
          The stdout should include "FAILOVER accepted by s1 (mode=coordinated)"
          The value "$(grep '^s0 ' "$calls")" should eq "s0 --raw INFO server"
          The contents of file "$sends" should eq "s1"
        End
      End

      It "probes again after a transient failure and caches only the successful reply"
        scenario=recover-probe
        version=timeout
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted by s0 (mode=coordinated)"
        The value "$(grep -c '^s0 --raw INFO server$' "$calls")" should eq 2
        The contents of file "$sends" should eq "s0"
      End

      It "restores priorities when all version probes fail"
        version=denied
        SENTINEL_POD_FQDN_LIST=s0,dead
        When call switchover_with_sentinel vk-1.svc
        The status should eq 1
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should not include "SENTINEL MASTER"
        The contents of file "$calls" should end with $'vk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    It "sends only to the ready Sentinel with an advertised address over TLS"
      SENTINEL_POD_FQDN_LIST=dead,stale,ready
      VALKEY_CLI_TLS_ARGS="--tls --cacert /tls/ca.crt"
      SENTINEL_PASSWORD="sentinelpass"
      VALKEY_DEFAULT_PASSWORD="valkeypass"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by ready (mode=coordinated)"
      The value "$(grep ' SENTINEL FAILOVER ' "$calls")" should eq "ready SENTINEL FAILOVER vk COORDINATED"
      The contents of file "$sends" should eq "ready"
      The value "$(grep '^dead ' "$calls")" should eq "dead --raw INFO server"
      The contents of file "$calls" should include "stale --raw SENTINEL REPLICAS vk"
      The contents of file "$calls" should include "verify vk-1.svc vk-0.svc"
      The contents of file "$calls" should not include "sleep"
    End

    It "skips a Sentinel reporting an s_down master and sends only to the healthy Sentinel"
      SENTINEL_POD_FQDN_LIST=s-down,ready
      target="${target/19999/8500}"
      peer="${peer/42/315}"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by ready"
      The contents of file "$calls" should include "s-down --raw SENTINEL MASTER vk"
      The contents of file "$calls" should include "ready --raw SENTINEL REPLICAS vk"
      The contents of file "$sends" should eq "ready"
    End

    It "times out without FAILOVER and restores all priorities when no Sentinel reports healthy master flags"
      SENTINEL_POD_FQDN_LIST=s-down,o-down,disconnected,forced,missing-flags
      When call switchover_with_sentinel vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$sends" should eq ""
      The contents of file "$calls" should include "missing-flags --raw SENTINEL MASTER vk"
      The contents of file "$calls" should not include "SENTINEL REPLICAS"
      The contents of file "$calls" should end with $'sleep 1\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
    End

    It "rechecks the next Sentinel after an explicit rejection and skips a stale one"
      SENTINEL_POD_FQDN_LIST=reject,stale,ready
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by ready"
      The stderr should include "rejected by reject: ERR failover in progress"
      The contents of file "$sends" should eq $'reject\nready'
      The value "$(grep ' SENTINEL FAILOVER ' "$calls")" should eq $'reject SENTINEL FAILOVER vk COORDINATED\nready SENTINEL FAILOVER vk COORDINATED'
      The contents of file "$calls" should include "ready --raw SENTINEL REPLICAS vk"
      The contents of file "$calls" should not include "sleep"
    End

    Context "when FAILOVER times out"
      Parameters:value 0 1
      It "verifies once before restoring priorities and returns the verification status ($1)"
        SENTINEL_POD_FQDN_LIST=timeout,ready
        verify_rc=$1
        wait_for_new_master() { echo "verify $*" >> "$calls"; return "$verify_rc"; }
        When call switchover_with_sentinel vk-1.svc
        The status should eq "$verify_rc"
        The stdout should include "Biasing"
        The stderr should include "outcome unknown"
        The contents of file "$sends" should eq "timeout"
        The contents of file "$calls" should end with $'timeout SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when Sentinel replies that a failover is in progress"
      Parameters:value INPROG '(error) INPROG'
      It "verifies without dispatching to another Sentinel ($1)"
        SENTINEL_POD_FQDN_LIST=inprog,ready
        inprog=$1
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "Biasing"
        The stderr should include "in progress"
        The contents of file "$sends" should eq "inprog"
        The value "$(grep ' SENTINEL FAILOVER ' "$calls")" should eq "inprog SENTINEL FAILOVER vk COORDINATED"
        The contents of file "$calls" should include "verify vk-1.svc vk-0.svc"
      End
    End

    Context "when the master snapshot shows a failover in progress"
      Parameters:value master,failover_in_progress s_down,master,failover_in_progress
      It "verifies without dispatching and then restores priorities ($1)"
        SENTINEL_POD_FQDN_LIST=switching,ready
        switching_flags=$1
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "Biasing"
        The stderr should include "failover already in progress on switching"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should end with $'switching --raw SENTINEL MASTER vk\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when the preferred candidate cannot be promoted"
      Parameters:value s_down disconnected link-down stale-info default-expiry info-limit ping-limit ok-ping-limit
      It "times out and restores without FAILOVER ($1)"
        case "$1" in
          link-down) target="${target/status$'\n'ok/status$'\n'down}" ;;
          stale-info) target="${target/19999/20000}" ;;
          ping-limit) target="${target/reply$'\n'5/reply$'\n'3001}" ;;
          ok-ping-limit) target="${target/reply$'\n'6/reply$'\n'3001}" ;;
          info-limit) master_reply="${master_reply/20000/60000}"; target="${target/19999/28000}" ;;
          default-expiry) master_reply=$'flags\nmaster\nnum-slaves\n2'; target="${target/19999/10000}" ;;
          *) target="${target/flags$'\n'slave/flags$'\n'slave,$1}" ;;
        esac
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$calls" should include "sleep 1"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$sends" should eq ""
      End
    End

    It "accepts fresh INFO with the default down-after and both pings at the eligibility limit"
      master_reply=$'flags\nmaster\nnum-slaves\n2'
      target="${target/19999/9999}"
      target="${target/reply$'\n'5/reply$'\n'3000}"
      target="${target/reply$'\n'6/reply$'\n'3000}"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "accepts INFO aged 27999ms when down-after is 60000ms"
      master_reply="${master_reply/20000/60000}"
      target="${target/19999/27999}"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "waits for a peer originally at 1 to converge and restores 1 after verification"
      peer_original=1
      peer="${peer%100}1"
      scenario=converge
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$calls" should include $'sleep 1\n'
      The contents of file "$calls" should include $'verify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 1'
      The contents of file "$sends" should eq "s0"
    End

    It "never fails over with a competing 1 and restores the peer on timeout"
      peer_original=1
      peer="${peer%100}1"
      When call switchover_with_sentinel vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$calls" should end with "vk-10.svc CONFIG SET replica-priority 1"
      The contents of file "$sends" should eq ""
    End

    It "rejects a competing replica missing from the local pod list"
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
      peer="${peer%100}1"
      When call switchover_with_sentinel vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$sends" should eq ""
    End

    It "accepts a non-competing priority other than the bias value"
      peer="${peer%100}2"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    Context "with a stale replica after scale-in"
      setup_ghost() {
        master_reply="${master_reply/num-slaves$'\n'2/num-slaves$'\n'3}"
        ghost="${peer/vk-10.svc/vk-9.svc}"
      }
      Before "setup_ghost"

      switch_with_ghost() {
        override="$peer"$'\n'"$target"$'\n'"$ghost"
        # The release branches have a separate entry point for targeted switchover.
        if declare -F switchover_with_sentinel >/dev/null; then
          switchover_with_sentinel vk-1.svc
        else
          switchover_with_candidate vk-1.svc
        fi
      }

      ghost_without_id() {
        ghost="${ghost/cafe1/}"
        ghost="${ghost/flags$'\n'slave/flags$'\n'$1}"
        ghost="${ghost/status$'\n'ok/status$'\n'err}"
        ghost="${ghost/42/0}"
        ghost="${ghost%100}$2"
      }

      It "immediately accepts two non-competing replicas sharing a runid"
        When call switch_with_ghost
        The status should be success
        The stdout should include "FAILOVER accepted"
        The contents of file "$sends" should eq "s0"
        The contents of file "$calls" should not include "sleep"
      End

      Context "when Sentinel has marked the stale replica down"
        Parameters:value s_down,slave,disconnected s_down,o_down,slave,disconnected
        It "accepts an empty runid with flags $1 and priority 100"
          ghost_without_id "$1" 100
          When call switch_with_ghost
          The status should be success
          The stdout should include "FAILOVER accepted"
          The contents of file "$sends" should eq "s0"
        End
      End

      Context "when the stale entry makes the snapshot unsafe"
        Parameters:value competing-peer duplicate-candidate disconnected competing-down ghost-candidate duplicate-name missing-id
        It "times out without FAILOVER and restores all priorities ($1)"
          case "$1" in
            competing-peer) ghost="${ghost%100}1" ;;
            duplicate-candidate|ghost-candidate)
              ghost="${target/10.0.0.2:31111/vk-9.svc:6379}"
              if [ "$1" = ghost-candidate ]; then
                # Only the stale name has connected to the candidate so far.
                target="${target/cafe/}"
                target="${target/flags$'\n'slave/flags$'\n'slave,disconnected}"
                target="${target/priority$'\n'1/priority$'\n'100}"
              fi
              ;;
            disconnected) ghost_without_id slave,disconnected 100 ;;
            competing-down) ghost_without_id s_down,slave,disconnected 1 ;;
            duplicate-name) ghost="${peer/cafe1/cafe2}" ;;
            missing-id)
              ghost_without_id s_down,slave,disconnected 100
              ghost="${ghost/runid$'\n\n'/}"
              ;;
          esac
          When call switch_with_ghost
          The status should be failure
          The stdout should include "Biasing"
          The stderr should include "30s"
          if [ "$1" = duplicate-candidate ]; then
            The stderr should include "WARNING: s0 lists candidate runid cafe on multiple replicas; stale entries need SENTINEL RESET"
          fi
          The contents of file "$sends" should eq ""
          The contents of file "$calls" should end with $'sleep 1\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
        End
      End
    End

    It "allows a never-promote peer in the snapshot without writing to it"
      peer_original=0
      peer="${peer%100}0"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$calls" should not include "vk-10.svc CONFIG SET"
    End

    Context "when the raw replies cannot establish a complete snapshot"
      Parameters:value empty missing-field bad-ping duplicate-id non-hex wrong-id noauth invalid-priority odd duplicate-field bad-down-after hidden master-timeout replicas-timeout duplicate-flags odd-switching
      It "rejects $1 without sending FAILOVER"
        case "$1" in
          empty) override="" ;;
          missing-field) target="${target/flags$'\n'slave$'\n'/}" ;;
          bad-ping) target="${target/reply$'\n'5/reply$'\n'x}" ;;
          duplicate-id) peer="${peer/cafe1/cafe}" ;;
          non-hex) peer="${peer/cafe1/zz}" ;;
          wrong-id) target="${target/cafe/cafe0}"; target="${target/10.0.0.2:31111/vk-1.svc:6379}" ;;
          noauth) override="NOAUTH Authentication required." ;;
          invalid-priority) peer="${peer%100}2x" ;;
          odd) target+=$'\nextra-key' ;;
          duplicate-field) target+=$'\nslave-priority\n1' ;;
          duplicate-flags) master_reply+=$'\nflags\nmaster,failover_in_progress' ;;
          odd-switching) master_reply=$'flags\nmaster,failover_in_progress\nextra-key' ;;
          bad-down-after) master_reply="${master_reply/20000/bad}" ;;
          hidden) master_reply=$'flags\nmaster\nnum-slaves\n3\ndown-after-milliseconds\n20000' ;;
          *) scenario=$1 ;;
        esac
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$calls" should include "s0 --raw SENTINEL MASTER vk"
        The contents of file "$sends" should eq ""
        if [ "$1" = duplicate-id ]; then
          The stderr should include "multiple replicas"
        fi
      End
    End

    Context "when INFO cannot establish a valid identity"
      Parameters:value invalid-id failed-id protocol-error
      It "aborts without biasing or dispatching ($1)"
        scenario=$1
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stderr should include "run_id"
        The contents of file "$calls" should not include "CONFIG SET"
        The contents of file "$sends" should eq ""
      End
    End

    It "retries a transient INFO server failure before biasing"
      scenario=retry-id
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "discards the snapshot after a failed final INFO and detects a concurrent priority change"
      scenario=retry-before-send
      When call switchover_with_sentinel vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "candidate"
      The contents of file "$calls" should include $'sleep 1\nvk-1.svc --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk'
      The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
      The contents of file "$sends" should eq ""
    End

    Context "when the candidate changes"
      Parameters:value restart restart-before-send changed-priority
      It "aborts immediately and restores the original priorities ($1)"
        scenario=$1
        if [ "$1" = restart ]; then peer="${peer%100}1"; fi
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "candidate"
        The stderr should not include "30s"
        The contents of file "$calls" should include "s0 --raw SENTINEL REPLICAS vk"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$sends" should eq ""
      End
    End

    Context "when an original priority is unknown"
      Parameters:value missing-current missing-candidate absent-current
      It "aborts before the first SET ($1)"
        scenario=$1
        if [ "$1" = absent-current ]; then VALKEY_POD_FQDN_LIST=vk-1.svc,vk-10.svc; fi
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stderr should include "priority"
        The stdout should include "Biasing"
        The contents of file "$calls" should not include "CONFIG SET"
        The contents of file "$sends" should eq ""
      End
    End

    It "skips a scaled-in pod in both bias and restore"
      scenario=deleted
      master_reply="${master_reply/num-slaves$'\n'2/num-slaves$'\n'1}"
      override="$target"
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The stderr should include "vk-10.svc"
      The contents of file "$calls" should include "vk-10.svc --raw CONFIG GET"
      The contents of file "$calls" should not include "vk-10.svc CONFIG SET"
    End

    Context "when CONFIG SET may already have reached the server"
      call_func_with_retry() { shift 2; "$@"; }

      It "restores even the candidate whose SET timed out and skips untouched peers"
        scenario=set-timeout
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "candidate"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$calls" should not include "vk-10.svc CONFIG SET"
        The contents of file "$sends" should eq ""
      End

      It "restores a live peer after its SET times out"
        scenario="peer-timeout"
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "failed to normalize priority"
        The contents of file "$calls" should include "vk-10.svc CONFIG SET replica-priority 37"
        The contents of file "$sends" should eq ""
      End
    End

    Context "with the production timeout wrapper"
      timeout() {
        echo "timeout $*" >> "$calls"
        shift
        "$@"
      }

      It "limits consecutive timeouts to one 30s budget and restores outside it"
        ut_mode=false
        SENTINEL_POD_FQDN_LIST=s0,s1,s2,s3,s4,s5,s6
        # Advance the shell clock in the caller, outside CLI command substitutions.
        unset SECONDS
        SECONDS=0
        check_sentinel_priority_ready() {
          run_with_timeout valkey-cli -h "$1" probe || :
          SECONDS=$((SECONDS + 5))
          if [ "$1" = s0 ]; then SECONDS=$((SECONDS + 2)); fi
          return 1
        }
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$calls" should include "timeout 5 valkey-cli -h s0 probe"
        The contents of file "$calls" should include "timeout 3 valkey-cli --no-auth-warning -h s5 -p 26379 --raw INFO server"
        The contents of file "$calls" should include "timeout 3 valkey-cli -h s5 probe"
        The contents of file "$calls" should not include "s6 probe"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$sends" should eq ""
      End

      It "allows the full five seconds for FAILOVER started one second before the deadline"
        ut_mode=false
        SENTINEL_SERVICE_PORT=26379
        unset SECONDS
        SECONDS=0
        check_sentinel_priority_ready() { SECONDS=29; }
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted by s0"
        The contents of file "$calls" should include "timeout 5 valkey-cli --no-auth-warning -h s0 -p 26379 SENTINEL FAILOVER vk COORDINATED"
        The contents of file "$sends" should eq "s0"
      End

      It "refuses to launch FAILOVER if the deadline expires just before dispatch"
        ut_mode=false
        check_sentinel_priority_ready() { return 0; }
        sentinel_cli_for() {
          _sentinel_cli=(valkey-cli -h "$1")
          if grep -q '^s0 --raw INFO server' "$calls"; then
            echo "dispatch guard" >> "$calls"
            SECONDS=$((SECONDS + 30))
          fi
        }
        When call switchover_with_sentinel vk-1.svc
        The status should be failure
        The contents of file "$calls" should include "dispatch guard"
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$sends" should eq ""
      End
    End
  End

  Describe "set_replica_priority()"
    It "rejects OK from a timed-out CONFIG SET"
      valkey-cli() { echo "OK"; return 124; }
      When call _do_set_replica_priority "valkey-1.svc" "1"
      The status should be failure
      The stderr should include "WARNING"
    End

    It "logs a warning and returns failure when CONFIG SET returns unexpected output"
      valkey-cli() {
        echo "(error) ERR"
      }
      When call set_replica_priority "valkey-1.headless.default.svc.cluster.local" "1"
      The status should be failure
      The stderr should include "WARNING"
    End

    It "succeeds silently when CONFIG SET returns OK"
      valkey-cli() {
        echo "OK"
      }
      When call set_replica_priority "valkey-1.headless.default.svc.cluster.local" "100"
      The status should be success
      The stderr should eq ""
    End

    It "succeeds when CONFIG SET returns OK\\r (carriage-return stripped)"
      valkey-cli() {
        printf "OK\r"
      }
      When call set_replica_priority "valkey-1.headless.default.svc.cluster.local" "1"
      The status should be success
      The stderr should eq ""
    End
  End


  Describe "wait_for_new_master()"
    setup() {
      unset SECONDS
      SECONDS=0
      export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local,valkey-2.headless.default.svc.cluster.local"
    }
    Before "setup"

    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }

    teardown() {
      unset VALKEY_POD_FQDN_LIST
    }
    After "teardown"

    Context "when expected candidate becomes master before timeout"
      It "returns success and prints confirmation"
        get_role() {
          case "$1" in
            *"valkey-1"*) echo "master" ;;
            *) echo "slave" ;;
          esac
        }
        When call wait_for_new_master "valkey-1.headless.default.svc.cluster.local" ""
        The status should be success
        The stdout should include "New primary confirmed"
        The stdout should include "valkey-1"
      End
    End

    Context "when fresh expected candidate is absent from stale VALKEY_POD_FQDN_LIST"
      It "still confirms the candidate by appending the action-time FQDN"
        export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local,valkey-2.headless.default.svc.cluster.local"
        get_role() {
          case "$1" in
            *"valkey-3"*) echo "master" ;;
            *) echo "slave" ;;
          esac
        }
        When call wait_for_new_master "valkey-3.headless.default.svc.cluster.local" "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "New primary confirmed"
        The stdout should include "valkey-3"
      End
    End

    Context "when no new master appears"
      It "times out after 300 seconds"
        get_role() { echo "slave"; }
        When call wait_for_new_master "valkey-1.headless.default.svc.cluster.local" ""
        The status should be failure
        The stderr should include "WARNING: could not confirm new primary within 300s"
        The variable SECONDS should eq 300
      End
    End

    Context "when the new primary is already master"
      Parameters:value valkey-1.svc ""
      It "waits for the old primary to report slave with expected FQDN '$1'"
        VALKEY_POD_FQDN_LIST=valkey-0.svc,valkey-1.svc
        get_role() {
          if [ "$1" = valkey-0.svc ] && (( SECONDS >= 3 )); then
            echo slave
          else
            echo master
          fi
        }
        When call wait_for_new_master "$1" valkey-0.svc
        The status should be success
        The stdout should eq $'Waiting for old primary valkey-0.svc to step down\nNew primary confirmed: valkey-1.svc'
        The variable SECONDS should eq 3
      End

      It "cannot confirm a switchover with an unreachable old primary (expected '$1')"
        VALKEY_POD_FQDN_LIST=valkey-1.svc
        get_role() {
          [ "$1" = valkey-1.svc ] || return 1
          echo master
        }
        When call wait_for_new_master "$1" valkey-0.svc
        The status should eq 1
        The stdout should include "Waiting for old primary valkey-0.svc to step down"
        The stdout should not include "New primary confirmed"
        The stderr should include "WARNING: could not confirm new primary within 300s"
        The variable SECONDS should eq 300
      End
    End

    Context "when expected_fqdn is empty — any new master is acceptable"
      It "returns success as soon as any non-excluded node reports master"
        get_role() {
          case "$1" in
            *"valkey-2"*) echo "master" ;;
            *) echo "slave" ;;
          esac
        }
        When call wait_for_new_master "" "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "New primary confirmed"
      End
    End

    Context "when the wrong pod becomes master (not the expected candidate)"
      It "does not return success for the wrong master — keeps waiting, returns success only for expected"
        get_role() {
          case "$1" in
            *"valkey-2"*) echo "master" ;;   # wrong pod is master
            *"valkey-1"*) echo "master" ;;   # expected pod also master (will match)
            *) echo "slave" ;;
          esac
        }
        # valkey-1 is expected; valkey-2 is also master but should be skipped
        When call wait_for_new_master "valkey-1.headless.default.svc.cluster.local" "valkey-0.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "valkey-1"
      End
    End
  End

  Describe "switchover_with_sentinel() — priority restore ordering"
    get_run_id() { echo "cafe"; }
    get_replica_priority() { echo "100"; }

    setup() {
      export VALKEY_COMPONENT_NAME="mycluster-valkey"
      export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local"
      export SENTINEL_SERVICE_PORT="26379"
      export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local"
      export KB_SWITCHOVER_CURRENT_FQDN="valkey-0.headless.default.svc.cluster.local"
    }
    Before "setup"

    teardown() {
      unset VALKEY_COMPONENT_NAME
      unset SENTINEL_POD_FQDN_LIST
      unset SENTINEL_SERVICE_PORT
      unset VALKEY_POD_FQDN_LIST
      unset KB_SWITCHOVER_CURRENT_FQDN
    }
    After "teardown"

    It "counts slow old-primary probes toward the 300s deadline and restores only after timeout"
      unset SECONDS
      SECONDS=7
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
      KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
      calls="${SHELLSPEC_TMPBASE}/slow-probes"
      : > "$calls"
      promoted=false
      wait_and_execute_targeted_failover() { promoted=true; }
      get_role() {
        if [ "$promoted" = false ]; then echo slave; return; fi
        if [ "$1" = vk-1.svc ]; then echo master; return; fi
        echo "probe $1" >> "$calls"
        return 1
      }
      sleep_when_ut_mode_false() {
        # Charge the 3s spent in each get_role subshell to the caller's clock.
        SECONDS=$((SECONDS + 3 + $1))
      }
      set_replica_priority() { echo "$SECONDS set $*" >> "$calls"; }
      When call switchover_with_sentinel vk-1.svc
      The status should eq 1
      The stdout should include "Waiting for old primary vk-0.svc to step down"
      The stderr should include "WARNING: could not confirm new primary within 300s"
      The variable SECONDS should eq 307
      The value "$(grep -c '^probe vk-0.svc$' "$calls")" should eq 50
      The contents of file "$calls" should end with $'probe vk-0.svc\n307 set vk-0.svc 100\n307 set vk-1.svc 100'
    End

    Context "when FAILOVER accepted and correct candidate becomes master — priorities restored after wait_for_new_master succeeds"
      It "restores priorities only after wait_for_new_master (not before), and returns success"
        restore_order=""
        get_role() { echo "slave"; }
        set_replica_priority() {
          if [ -z "${wfnm_done:-}" ]; then
            restore_order="${restore_order}bias:"
          else
            restore_order="${restore_order}restore:"
          fi
          echo "SET_PRIO:${1}:${2}"
          return 0
        }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() {
          wfnm_done=1
          restore_order="${restore_order}wfnm:"
          return 0
        }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "Biasing"
        # wfnm must appear before 'restore' in the ordering string
        The variable restore_order should include "wfnm:restore:"
        The variable restore_order should not include "restore:wfnm:"
      End
    End

    Context "when execute_sentinel_failover fails — priorities restored before returning failure"
      It "restores all replica priorities to 100 and returns failure"
        get_role() { echo "slave"; }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 1; }
        wait_for_new_master() { echo "SHOULD_NOT_BE_CALLED"; return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be failure
        The stdout should include "SET_PRIO:valkey-0.headless.default.svc.cluster.local:100"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:100"
        The stdout should not include "SHOULD_NOT_BE_CALLED"
      End
    End

    Context "when pods carry user-configured replica-priority values"
      It "restores the captured original priorities instead of hardcoded 100"
        get_role() { echo "slave"; }
        get_replica_priority() {
          case "${1}" in
            valkey-0.*) echo "42" ;;
            valkey-1.*) echo "25" ;;
            *) echo "100" ;;
          esac
        }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        # Bias still uses 1/100 so Sentinel deterministically picks the candidate...
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:1"
        The stdout should include "SET_PRIO:valkey-0.headless.default.svc.cluster.local:100"
        # ...but the restore puts back the captured user values, not 100.
        The stdout should include "SET_PRIO:valkey-0.headless.default.svc.cluster.local:42"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:25"
      End

      It "preserves never-promote (priority 0) replicas through bias and restore"
        get_role() { echo "slave"; }
        get_replica_priority() {
          case "${1}" in
            valkey-0.*) echo "0" ;;     # never-promote replica
            *) echo "100" ;;
          esac
        }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "Preserving never-promote replica-priority=0 on valkey-0.headless.default.svc.cluster.local"
        The stdout should not include "SET_PRIO:valkey-0."
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:1"
      End

      It "warns but proceeds when the explicit candidate itself has priority 0"
        get_role() { echo "slave"; }
        get_replica_priority() {
          case "${1}" in
            valkey-1.*) echo "0" ;;
            *) echo "100" ;;
          esac
        }
        set_replica_priority() { echo "SET_PRIO:${1}:${2}"; return 0; }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel "valkey-1.headless.default.svc.cluster.local"
        The status should be success
        The stderr should include "never-promote"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:1"
        The stdout should include "SET_PRIO:valkey-1.headless.default.svc.cluster.local:0"
      End
    End

    Context "when successful candidate is absent from stale VALKEY_POD_FQDN_LIST"
      It "restores the requested candidate after wait_for_new_master"
        restore_order=""
        export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local"
        get_role() { echo "slave"; }
        set_replica_priority() {
          if [ -z "${wfnm_done:-}" ]; then
            restore_order="${restore_order}bias:${1}:${2}|"
          else
            restore_order="${restore_order}restore:${1}:${2}|"
          fi
          echo "SET_PRIO:${1}:${2}"
          return 0
        }
        wait_and_execute_targeted_failover() { return 0; }
        wait_for_new_master() {
          wfnm_done=1
          restore_order="${restore_order}wfnm|"
          return 0
        }
        When call switchover_with_sentinel "valkey-3.headless.default.svc.cluster.local"
        The status should be success
        The stdout should include "SET_PRIO:valkey-3.headless.default.svc.cluster.local:1"
        The variable restore_order should include "restore:valkey-3.headless.default.svc.cluster.local:100|"
        The variable restore_order should include "wfnm|restore:valkey-0.headless.default.svc.cluster.local:100|"
      End
    End
  End

  Describe "switchover_with_sentinel() — no-candidate path"
    setup() {
      export VALKEY_COMPONENT_NAME="mycluster-valkey"
      export SENTINEL_POD_FQDN_LIST="sentinel-0.headless.default.svc.cluster.local"
      export SENTINEL_SERVICE_PORT="26379"
      export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local"
      export KB_SWITCHOVER_CURRENT_FQDN="valkey-0.headless.default.svc.cluster.local"
    }
    Before "setup"

    teardown() {
      unset VALKEY_COMPONENT_NAME
      unset SENTINEL_POD_FQDN_LIST
      unset SENTINEL_SERVICE_PORT
      unset VALKEY_POD_FQDN_LIST
      unset KB_SWITCHOVER_CURRENT_FQDN
    }
    After "teardown"

    get_role() { echo master; }

    Context "when checking the old primary before untargeted failover"
      setup_guard() {
        unset SECONDS VALKEY_CLI_TLS_ARGS SENTINEL_PASSWORD
        SECONDS=0
        VALKEY_COMPONENT_NAME=vk
        SENTINEL_POD_FQDN_LIST=s0
        VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
        KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
        calls="${SHELLSPEC_TMPBASE}/untargeted-calls"
        : > "$calls"
        current_role=slave
        other_role=master
      }
      Before "setup_guard"

      sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
      get_role() {
        echo "role $1" >> "$calls"
        case "$1" in
          vk-0.svc) [ "$current_role" != offline ] || return 1; echo "$current_role" ;;
          vk-1.svc) echo "$other_role" ;;
          *) return 1 ;;
        esac
      }
      valkey-cli() {
        shift 5 # --no-auth-warning -h HOST -p PORT
        echo "$*" >> "$calls"
        if [ "$*" = "--raw INFO server" ]; then sentinel_info 9.2.2; else echo OK; fi
      }

      It "confirms another master without --raw INFO server or FAILOVER after the old primary steps down"
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should eq $'Old primary vk-0.svc already stepped down; verifying without dispatch\nNew primary confirmed: vk-1.svc'
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc\nrole vk-0.svc'
      End

      It "times out without --raw INFO server or FAILOVER if the old primary stepped down but no master appears"
        other_role=slave
        When call switchover_with_sentinel ""
        The status should eq 1
        The stdout should include "already stepped down; verifying without dispatch"
        The stderr should include "could not confirm new primary within 300s"
        The stderr should include "ERROR: no new primary confirmed after Sentinel failover request"
        The variable SECONDS should eq 300
        The contents of file "$calls" should not include "INFO server"
        The contents of file "$calls" should not include "FAILOVER"
        The value "$(grep -c '^role vk-1.svc$' "$calls")" should eq 100
      End

      It "rejects a second master before dispatch"
        current_role=master
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "another primary vk-1.svc"
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc'
      End

      It "verifies the original primary when a peer has already taken over"
        current_role=offline
        wait_for_new_master() { echo "verify $#:$1:$2" >> "$calls"; }
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "Primary already moved from vk-0.svc to vk-1.svc"
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc\nverify 2::vk-0.svc'
      End

      It "excludes the unreadable primary itself from the scan for a replacement"
        current_role=offline other_role=slave
        VALKEY_POD_FQDN_LIST=vk-0.other,vk-1.svc
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "current primary"
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc'
      End

      It "requires a unique master when no current primary is given"
        unset KB_SWITCHOVER_CURRENT_FQDN
        other_role=slave
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "expected exactly one current master"
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc'
      End
    End
  End

  Describe "untargeted Sentinel failover"
    setup_untargeted() {
      unset SECONDS VALKEY_CLI_TLS_ARGS SENTINEL_PASSWORD
      SECONDS=0
      VALKEY_COMPONENT_NAME=vk
      SENTINEL_POD_FQDN_LIST=s0
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-10.svc
      KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
      KB_SWITCHOVER_CANDIDATE_FQDN=""
      calls="$SHELLSPEC_TMPBASE/untargeted-calls"
      winner="$SHELLSPEC_TMPBASE/untargeted-winner"
      : > "$calls"
      : > "$winner"
      p1=100 p10=100 offset1=58 offset10=97
      p2="" view=clean version=9.2.2 reply=OK
      address=vk-1.svc:6379
      fail_set="" read_error="" master_fault="" fault_phase=ready
    }
    Before "setup_untargeted"

    # Let the R6 baseline reach its election on systems without /proc/uptime.
    monotonic_cs() { echo 100; }
    sleep_when_ut_mode_false() {
      echo "sleep $1" >> "$calls"
      SECONDS=$((SECONDS + $1))
    }
    get_role() {
      local primary=vk-0.svc
      if [ "$read_error" = role ] && [ "$1" = vk-1.svc ]; then
        echo "probe $1" >> "$calls"
        if [ "$(grep -c '^probe vk-1.svc$' "$calls")" -eq 1 ]; then return 1; fi
      fi
      if [ -s "$winner" ]; then
        read -r primary < "$winner"
        if [ "$primary" = vk-3.svc ]; then primary=vk-1.svc; fi
        echo "role $1" >> "$calls"
      fi
      if [ "$1" = "$primary" ]; then echo master; else echo slave; fi
    }
    get_run_id() {
      case "$1" in
        vk-0.svc) echo feed ;;
        vk-1.svc) echo cafe ;;
        vk-2.svc) echo face ;;
        vk-10.svc)
          if [ "$read_error" = runid ] && (( SECONDS == 0 )); then return 1; fi
          echo beef ;;
      esac
    }
    get_replica_priority() {
      case "$1" in
        vk-0.svc) echo 42 ;;
        vk-1.svc) echo "$p1" ;;
        vk-2.svc) echo "$p2" ;;
        vk-10.svc)
          if [ "$read_error" = priority ] && (( SECONDS == 0 )); then return 1; fi
          echo "$p10" ;;
      esac
    }
    set_replica_priority() {
      echo "SET $1 $2" >> "$calls"
      if [ "$1 $2" = "$fail_set" ] && [ "$2" != 0 ]; then return 1; fi
      case "$1" in
        vk-1.svc) p1=$2 ;;
        vk-2.svc) p2=$2 ;;
        vk-10.svc) p10=$2 ;;
      esac
      [ "$1 $2" != "$fail_set" ] # A lost reply can follow a successful SET.
    }
    replica() {
      printf 'name\n%s\nrunid\n%s\nslave-priority\n%s\nflags\n%s\n' "$1" "$2" "$3" "${4:-slave}"
      printf 'role-reported\nslave\nmaster-link-status\nok\ninfo-refresh\n42\nlast-ping-reply\n3\nlast-ok-ping-reply\n4\n'
    }
    # Sentinel skips priority zero, then sorts by priority, descending offset and runid.
    elect() {
      local name1=vk-1.svc
      if [ "$view" = ghost ]; then name1=vk-3.svc; fi
      {
        echo "$p1 $offset1 cafe $name1"
        if [ -n "$p2" ]; then echo "$p2 58 face vk-2.svc"; fi
        echo "$p10 $offset10 beef vk-10.svc"
      } | awk '$1 > 0' | sort -k1,1n -k2,2nr -k3,3 | awk 'NR == 1 {print $4}' > "$winner"
    }
    master_snapshot() {
      local phase=discover id=feed flags=master reported=master count=2
      case "$2" in
        duplicate|ghost|truncated|lagging) count=3 ;;
        down) count=4 ;;
      esac
      if [ -n "$p2" ]; then count=$((count + 1)); fi
      if [ -n "${target_deadline:-}" ]; then phase=ready; fi
      if [ "$1" = s0 ] && [ "$phase" = "$fault_phase" ]; then
        case "$master_fault" in
          switching) flags=master,failover_in_progress; echo vk-10.svc > "$winner" ;;
          changed) id=beef; echo vk-10.svc > "$winner" ;;
          missing) printf 'flags\nmaster\nnum-slaves\n%s\n' "$count"; return ;;
          empty) id="" ;;
          invalid) id=xyz ;;
          disconnected) flags=s_down,master,disconnected; id=beef ;;
          demoted) reported=slave; id=beef ;;
        esac
      fi
      printf 'flags\n%s\nrole-reported\n%s\nrunid\n%s\nnum-slaves\n%s\n' "$flags" "$reported" "$id" "$count"
    }
    replica_snapshot() {
      case "$1" in
        ghost)
          replica vk-1.svc:6379 dead 25 s_down,slave
          replica vk-3.svc:6379 cafe "$p1" ;;
        all-alias)
          replica vk-3.svc:6379 cafe "$p1"
          replica vk-4.svc:6379 beef "$p10"
          return ;;
        two-ghosts)
          replica vk-3.svc:6379 cafe "$p1"
          replica vk-4.svc:6379 face "$p2" ;;
        *)
          replica "$address" cafe "$p1"
          case "$1" in
            duplicate) replica vk-3.svc:6379 cafe "$p1" ;;
            truncated) if (( SECONDS > 0 )); then replica vk-3.svc:6379 cafe "$p1"; fi ;;
            lagging) replica vk-3.svc:6379 cafe 100 slave,disconnected ;;
            down)
              replica vk-8.svc:6379 "" 1 s_down,slave,disconnected
              replica vk-9.svc:6379 dead 1 o_down,slave,disconnected ;;
          esac
          if [ -n "$p2" ]; then replica vk-2.svc:6379 face "$p2"; fi ;;
      esac
      replica vk-10.svc:6379 beef "$p10"
    }
    valkey-cli() {
      local host=$3 snapshot=$view
      # Both REPLICAS and the election see Sentinel's cached priority until refresh.
      if [ "$view" = stale-priority ] && (( SECONDS == 0 )); then local p1=100; fi
      shift 5
      echo "$host $*" >> "$calls"
      if [ "$view" = mixed ] && [ "$host" = s1 ]; then snapshot=duplicate; fi
      case "$*" in
        "--raw INFO server") sentinel_info "$version" ;;
        "--raw SENTINEL MASTER vk") master_snapshot "$host" "$snapshot" ;;
        "--raw SENTINEL REPLICAS vk") replica_snapshot "$snapshot" ;;
        "SENTINEL FAILOVER vk COORDINATED"|"SENTINEL FAILOVER vk")
          if [ "$reply" = reject ]; then echo "ERR rejected"; return; fi
          elect
          if [ "$reply" = unknown ]; then return 124; fi
          echo OK ;;
        *) return 1 ;;
      esac
    }

    It "Z1 keeps equal priorities and promotes offset 97 over the first replica at 58"
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should include "New primary confirmed: vk-10.svc"
      The contents of file "$winner" should eq "vk-10.svc"
      The contents of file "$calls" should not include "SET"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should end with $'role vk-10.svc\nrole vk-0.svc'
    End

    It "Z2 excludes the alias at offset 120 and promotes 97 over 58 before restoring"
      view=duplicate offset1=120 p2=100
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-2.svc,vk-10.svc
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should include "New primary confirmed: vk-10.svc"
      The stderr should include "multiple replicas"
      The contents of file "$winner" should eq "vk-10.svc"
      The value "$(grep '^SET' "$calls")" should eq $'SET vk-1.svc 0\nSET vk-1.svc 100'
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should end with $'role vk-10.svc\nrole vk-0.svc\nSET vk-1.svc 100'
    End

    It "Z3 promotes priority 20 at offset 58 over priority 100 at 97 without writes"
      offset1=97 p10=20 offset10=58
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should include "New primary confirmed: vk-10.svc"
      The contents of file "$winner" should eq "vk-10.svc"
      The contents of file "$calls" should not include "SET"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
    End

    Context "T2 quarantine"
      Parameters:value duplicate ghost mixed truncated
      It "quarantines and restores only the aliased priority 1 replica ($1)"
        view=$1 p1=1
        if [ "$1" = mixed ] || [ "$1" = duplicate ]; then SENTINEL_POD_FQDN_LIST=s0,s1; fi
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "accepted by s0"
        The stdout should include "New primary confirmed: vk-10.svc"
        if [ "$1" = ghost ]; then
          The stderr should include "ghost_alias for vk-1.svc"
        else
          The stderr should include "multiple replicas"
        fi
        if [ "$1" = truncated ]; then
          The stderr should include "reports 3 replicas but lists 2"
          The variable SECONDS should eq 1
        else
          The variable SECONDS should eq 0
        fi
        The value "$(grep '^SET' "$calls")" should eq $'SET vk-1.svc 0\nSET vk-1.svc 1'
        The contents of file "$calls" should end with $'role vk-0.svc\nSET vk-1.svc 1'
      End
    End

    Context "T2 incomplete quarantine"
      It "does not dispatch on a disconnected alias still reporting positive priority"
        view=lagging
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "within 30s"
        The variable SECONDS should eq 30
        The contents of file "$calls" should not include "FAILOVER"
        The value "$(grep '^SET' "$calls")" should eq $'SET vk-1.svc 0\nSET vk-1.svc 100'
      End

      It "restores both recorded priorities if the second quarantine write loses its reply"
        view=two-ghosts p1=25 p2=37 fail_set="vk-2.svc 0"
        VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-2.svc,vk-10.svc
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "ghost_alias"
        The contents of file "$calls" should not include "FAILOVER"
        The contents of file "$calls" should end with $'SET vk-1.svc 0\nSET vk-2.svc 0\nSET vk-1.svc 25\nSET vk-2.svc 37'
      End
    End

    Context "T3 advertised addresses"
      Parameters:value 10.0.0.2:31111 "[2001:db8::2]:31111" abc.elb.amazonaws.com:6379
      It "matches $1 by runid without quarantining"
        address=$1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The contents of file "$calls" should not include "SET"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
    End

    Context "T4 no eligible replica"
      Parameters:value all-alias all-zero scaled-in no-replica
      It "fails without sleeping, writing or dispatching ($1)"
        case "$1" in
          all-alias) view=all-alias ;;
          all-zero) p1=0 p10=0 ;;
          scaled-in) view=duplicate VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc ;;
          no-replica) VALKEY_POD_FQDN_LIST=vk-0.svc ;;
        esac
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "ERROR: no eligible replica for Sentinel failover"
        The variable SECONDS should eq 0
        The contents of file "$calls" should not include "sleep"
        The contents of file "$calls" should not include "SET"
        The contents of file "$calls" should not include "FAILOVER"
      End
    End

    Context "T4 mixed priorities"
      It "skips a never-promote replica without writing to it"
        p1=0
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The stderr should include "skipping vk-1.svc with replica-priority=0 (never-promote)"
        The contents of file "$calls" should not include "SET"
      End
    End

    Context "T5 concurrent failover and stale views"
      Parameters
        discover switching
        discover changed
        ready switching
        ready changed
      End
      It "verifies without redispatch when the primary is $2 during $1"
        view=duplicate fault_phase=$1 master_fault=$2
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The contents of file "$calls" should not include "FAILOVER"
        The variable SECONDS should eq 0
        if [ "$1" = ready ]; then
          The stderr should include "multiple replicas"
          The value "$(grep '^SET' "$calls")" should eq $'SET vk-1.svc 0\nSET vk-1.svc 100'
          The contents of file "$calls" should end with $'role vk-0.svc\nSET vk-1.svc 100'
        else
          The contents of file "$calls" should not include "SET"
          The contents of file "$calls" should not include "REPLICAS"
        fi
      End
    End

    Context "T5 stale primary"
      Parameters:value missing empty invalid disconnected demoted
      It "skips a stale primary view ($1) after quarantine and dispatches once through s1"
        view=duplicate master_fault=$1
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "accepted by s1"
        The stderr should include "multiple replicas"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The value "$(grep -c '^s0 --raw SENTINEL REPLICAS' "$calls")" should eq 1
        The contents of file "$calls" should include $'s1 --raw SENTINEL REPLICAS vk\ns1 SENTINEL FAILOVER vk COORDINATED'
        The contents of file "$calls" should end with $'role vk-0.svc\nSET vk-1.svc 100'
      End
    End

    Context "T5 replica snapshots"
      It "ignores priority 1 on down replicas with empty and stale runids"
        view=down
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The contents of file "$calls" should not include "SET"
      End
    End

    Context "T5 unknown active runid"
      It "blocks a ghost when the replica role probe fails once"
        view=ghost read_error=role offset1=120
        When call switchover_with_sentinel ""
        The status should eq 1
        The stdout should eq ""
        The stderr should include "within 30s"
        The variable SECONDS should eq 30
        The contents of file "$calls" should not include "SET"
        The contents of file "$calls" should not include "FAILOVER"
        The contents of file "$winner" should eq ""
      End

      It "waits for Sentinel to refresh a never-promote replica's priority"
        view=stale-priority p1=0 offset1=120
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The stderr should include "skipping vk-1.svc with replica-priority=0 (never-promote)"
        The variable SECONDS should eq 1
        The contents of file "$calls" should not include "SET"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$winner" should eq "vk-10.svc"
      End
    End

    Context "T5 snapshot completeness"
      Parameters:value 0 1
      It "rejects a truncated view even with a healthy replica (discover_only=$1)"
        view=truncated
        When call check_sentinel_untargeted_ready s0 feed $'vk-1.svc\tcafe\t100\nvk-10.svc\tbeef\t100' "" "$1"
        The status should eq 1
        The stdout should eq ""
        The stderr should include "reports 3 replicas but lists 2"
      End
    End

    Context "T5 unsafe active records"
      Parameters:value old-master wrong-role empty-id bad-id quarantine-host quarantine-id
      It "vetoes $1 even if another replica is healthy"
        raw=$(replica vk-1.svc:6379 cafe 100)
        quarantine=""
        case "$1" in
          old-master) raw=${raw/cafe/feed} ;;
          wrong-role) raw=${raw/role-reported$'\n'slave/role-reported$'\n'master} ;;
          empty-id) raw=${raw/cafe/} ;;
          bad-id) raw=${raw/cafe/xyz} ;;
          quarantine-host) quarantine=vk-1.svc raw=${raw/cafe/abcd} ;;
          quarantine-id) quarantine=vk-1.svc raw=${raw/vk-1.svc/10.0.0.2} ;;
        esac
        replica_snapshot() { echo "$raw"; replica vk-10.svc:6379 beef 100; }
        When call check_sentinel_untargeted_ready s0 feed $'vk-1.svc\tcafe\t100\nvk-10.svc\tbeef\t100' "$quarantine"
        The status should eq 1
        The stdout should eq ""
      End
    End

    Context "T6 primary guard and probe budgets"
      Parameters:value priority runid
      It "rebuilds the live list on a transient $1 read failure"
        read_error=$1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The variable SECONDS should eq 1
        The contents of file "$calls" should not include "SET"
      End
    End

    Context "T6 deadlines and dispatch"
      It "verifies against the departing primary even when the list omits it"
        VALKEY_POD_FQDN_LIST=vk-1.svc,vk-10.svc
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The contents of file "$calls" should end with $'role vk-10.svc\nrole vk-0.svc'
        The contents of file "$calls" should not include "SET"
      End

      It "allows five seconds per discovery probe and stops retrying at ten seconds"
        ut_mode=false
        timeout() { echo "timeout $1" >> "$calls"; return 124; }
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "no eligible replica"
        The variable SECONDS should eq 10
        The value "$(grep -c '^timeout 5$' "$calls")" should eq 11
        The contents of file "$calls" should not include "SET"
      End

      It "discovers the old master and verifies after plain 8.1.8 FAILOVER"
        unset KB_SWITCHOVER_CURRENT_FQDN
        VALKEY_POD_FQDN_LIST=vk-1.svc,vk-0.svc,vk-10.svc
        version=8.1.8
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "mode=legacy"
        The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
        The value "$(grep FAILOVER "$calls")" should eq "s0 SENTINEL FAILOVER vk"
        The contents of file "$calls" should end with "role vk-0.svc"
      End

      It "restores quarantine on rejection throughout the 30s dispatch budget"
        view=duplicate reply=reject
        When call switchover_with_sentinel ""
        The status should eq 1
        The stderr should include "rejected by s0"
        The stderr should include "within 30s"
        The variable SECONDS should eq 30
        The contents of file "$calls" should end with "SET vk-1.svc 100"
      End

      It "verifies an unknown outcome without dispatching to another Sentinel"
        view=duplicate reply=unknown
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "New primary confirmed: vk-10.svc"
        The stderr should include "outcome unknown"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should end with $'role vk-0.svc\nSET vk-1.svc 100'
      End

      It "propagates the verification status and still restores after verification fails"
        view=duplicate
        wait_for_new_master() { echo "verify $#:$1:$2" >> "$calls"; return 17; }
        When call switchover_with_sentinel ""
        The status should eq 17
        The stdout should include "accepted by s0"
        The stderr should include "multiple replicas"
        The stderr should include "ERROR: no new primary confirmed after Sentinel failover request"
        The contents of file "$calls" should end with $'verify 2::vk-0.svc\nSET vk-1.svc 100'
      End
    End

    It "T7 lists every failed restore on abort and gives each attempt its own timeout"
      target_deadline=-1
      _orig_prio_fqdns=(vk-1.svc vk-2.svc)
      _orig_prio_values=(25 37)
      _biased_indices=(0 1)
      ut_mode=false
      set_replica_priority() { run_with_timeout "$@"; }
      timeout() { echo "$*" >> "$calls"; return 124; }
      When call restore_untargeted_quarantine 0
      The status should eq 1
      The stderr should eq "ERROR: failed to restore quarantined replica-priority on: vk-1.svc=25 vk-2.svc=37"
      The contents of file "$calls" should eq $'5 vk-1.svc 25\n5 vk-2.svc 37'
    End

    It "T7 reports a failed restore after promotion and restores the other replica"
      view=two-ghosts p1=25 p2=37 fail_set="vk-1.svc 25"
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-2.svc,vk-10.svc
      When call switchover_with_sentinel ""
      The status should eq 1
      The stdout should include "New primary confirmed: vk-10.svc"
      The stderr should end with "ERROR: switchover completed, but failed to restore quarantined replica-priority on: vk-1.svc=25"
      The value "$(grep '^SET' "$calls")" should eq $'SET vk-1.svc 0\nSET vk-2.svc 0\nSET vk-1.svc 25\nSET vk-2.svc 37'
      The contents of file "$calls" should end with $'role vk-0.svc\nSET vk-1.svc 25\nSET vk-2.svc 37'
      The variable p1 should eq 0
      The variable p2 should eq 37
    End
  End

  Describe "no-Sentinel switchover contract"
    switchover_script="../scripts/switchover.sh"

    It "fails closed instead of using manual best-effort promotion"
      When call grep -F "switchover is unsupported without Sentinel" "${switchover_script}"
      The status should be success
      The stdout should include "unsupported without Sentinel"
    End

    It "does not leave manual confirmation failures as best-effort success"
      When call grep -F "wait_until_master \"\${target_fqdn}\" 10 || true" "${switchover_script}"
      The status should be failure
    End
  End
End
