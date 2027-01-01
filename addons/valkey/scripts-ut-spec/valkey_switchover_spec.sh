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

  sentinel_tilt_info() {
    local state=0
    case "$1" in
      s0) state=${tilt_s0:-0} ;;
      s1) state=${tilt_s1:-0} ;;
    esac
    case "$state" in
      timeout) return 124 ;;
      partial) printf 'sentinel_tilt:0\r\n'; return 1 ;;
      denied) printf 'sentinel_tilt:0\r\n-NOAUTH Authentication required.\r\n' ;;
      empty) return 0 ;;
      missing) printf '# Sentinel\r\nsentinel_masters:1\r\n' ;;
      duplicate) printf 'sentinel_tilt:0\r\nsentinel_tilt:0\r\n' ;;
      mixed) printf 'sentinel_tilt:1\r\nsentinel_tilt:0\r\n' ;;
      *) printf '# Sentinel\r\nsentinel_tilt:%s\r\n' "$state" ;;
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

  Describe "parse_sentinel_master_committed()"
    It "matches a hexadecimal runid literally and ignores unrelated fields"
      When call parse_sentinel_master_committed $'runid\r\n1234e5\r\nNew_Field\r\nvalue\r\nflags\r\nmaster\r' 1234e5
      The status should be success
      The stdout should eq ""
    End

    Parameters
      numeric-alias   $'flags\nmaster\nrunid\n1234e5' 123400000
      non-hex         $'flags\nmaster\nrunid\nxyz' xyz
      empty-expected  $'flags\nmaster\nrunid\ncafe' ''
      missing-flags   $'runid\ncafe' cafe
      missing-runid   $'flags\nmaster' cafe
      duplicate-flags $'flags\nmaster\nflags\nmaster\nrunid\ncafe' cafe
      duplicate-runid $'flags\nmaster\nrunid\ncafe\nrunid\ncafe' cafe
    End
    It "rejects $1"
      When call parse_sentinel_master_committed "$2" "$3"
      The status should eq 1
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
          sentinel-0.*) printf 'flags\nmaster\nrunid\ncafe\n' ;;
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
        It "verifies the candidate without excluding it when CURRENT is '$1'"
          KB_SWITCHOVER_CURRENT_FQDN=$1
          wait_for_new_master() { echo "verify $#:$1:$2" >> "$calls"; }
          When call switchover_with_sentinel "$candidate"
          The status should be success
          The stderr should include "idempotent"
          The contents of file "$calls" should eq "verify 2:$candidate:"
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
        *" --raw INFO sentinel")
          if [ "$scenario" = at-limit ]; then advance_clock 200; fi
          sentinel_tilt_info "$host"
          ;;
        *" --raw SENTINEL MASTER vk")
          case "$host" in
            s0)
              case "$scenario" in
                switching) reply=$'flags\nmaster,failover_in_progress' ;;
                malformed-master) reply=flags ;;
                partial-master) printf 'flags\nmaster,failover_in_progress\n'; return 124 ;;
                *) reply=$master_reply ;;
              esac ;;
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
        recover-tilt) tilt_s0=0; scenario="" ;;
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

      It "excludes 2s version and TILT probes from the 1500ms snapshot limit"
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

    It "verifies targeted failover already in progress on tilted s0 without dispatch"
      SENTINEL_POD_FQDN_LIST=s0,s1
      tilt_s0=1 scenario=switching
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should eq "Biasing Sentinel toward candidate vk-1.svc..."
      The stderr should eq "WARNING: failover already in progress on s0; not dispatching, verifying data plane"
      The contents of file "$calls" should end with $'s0 --raw SENTINEL MASTER vk\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      The contents of file "$calls" should not include FAILOVER
      The contents of file "$calls" should not include "s1 "
      The contents of file "$calls" should not include REPLICAS
    End

    Context "targeted switchover with confirmed TILT"
      Parameters
        1 ''
        2 ''
        1 malformed-master
        1 partial-master
      End
      It "checks only MASTER on tilted s0 before dispatching to s1 ($1 $2)"
        SENTINEL_POD_FQDN_LIST=s0,s1
        tilt_s0=$1 scenario=$2
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should eq $'Biasing Sentinel toward candidate vk-1.svc...\nSentinel FAILOVER accepted by s1 (mode=coordinated)'
        The stderr should eq "WARNING: Sentinel s0 is in TILT, skipping"
        The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk'
        The value "$(grep FAILOVER "$calls")" should eq "s1 SENTINEL FAILOVER vk COORDINATED"
      End
    End

    Context "targeted switchover with invalid INFO sentinel"
      Parameters:value 00 timeout partial denied empty missing duplicate mixed
      It "skips s0 without reading MASTER after invalid INFO ($1)"
        SENTINEL_POD_FQDN_LIST=s0,s1
        tilt_s0=$1
        When call switchover_with_sentinel vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted by s1"
        The stderr should eq ""
        The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel'
        The value "$(grep FAILOVER "$calls")" should eq "s1 SENTINEL FAILOVER vk COORDINATED"
      End
    End

    It "rechecks TILT with cached versions when only s0 recovers on the next pass"
      SENTINEL_POD_FQDN_LIST=s0,s1
      tilt_s0=1 tilt_s1=1
      scenario=recover-tilt
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by s0"
      The stderr should include "s0 is in TILT"
      The stderr should include "s1 is in TILT"
      The value "$(grep '^s[01] --raw INFO' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns1 --raw INFO server\ns1 --raw INFO sentinel\ns0 --raw INFO sentinel'
      The value "$(grep FAILOVER "$calls")" should eq "s0 SENTINEL FAILOVER vk COORDINATED"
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
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk COORDINATED'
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
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk'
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
      The contents of file "$calls" should include $'sleep 1\nvk-1.svc --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk'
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
        The contents of file "$calls" should include "timeout 3 valkey-cli --no-auth-warning -h s5 -p 26379 --raw INFO sentinel"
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
          if grep -q '^s0 --raw INFO sentinel' "$calls"; then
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
      VALKEY_COMPONENT_NAME=vk
      SENTINEL_POD_FQDN_LIST=s0
      export VALKEY_POD_FQDN_LIST="valkey-0.headless.default.svc.cluster.local,valkey-1.headless.default.svc.cluster.local,valkey-2.headless.default.svc.cluster.local"
    }
    Before "setup"

    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
    get_run_id() { echo cafe; }
    valkey-cli() {
      [[ "$*" == *" --raw SENTINEL MASTER vk" ]] || return 1
      printf 'flags\nmaster\nrunid\ncafe\n'
    }

    teardown() {
      unset VALKEY_POD_FQDN_LIST VALKEY_COMPONENT_NAME SENTINEL_POD_FQDN_LIST
    }
    After "teardown"

    Context "after the data nodes have switched roles"
      setup_roles() {
        VALKEY_POD_FQDN_LIST=vk-0.svc,,vk-1.svc
        calls="$SHELLSPEC_TMPBASE/confirmation-calls"
        : > "$calls"
      }
      Before "setup_roles"

      get_role() {
        if [ "$1" = vk-0.svc ]; then echo slave; else echo master; fi
      }

      It "reads the live run_id once per round, including after a restart"
        get_run_id() {
          echo "$SECONDS $*" >> "$calls"
          case "$SECONDS" in
            0) return 1 ;;
            3) echo dead ;;
            *) echo cafe ;;
          esac
        }
        When call wait_for_new_master "" vk-0.svc
        The status should be success
        The contents of file "$calls" should eq $'0 vk-1.svc 1\n3 vk-1.svc 1\n6 vk-1.svc 1'
        The stdout should eq $'Waiting for new primary vk-1.svc run_id\nWaiting for Sentinel quorum to commit vk-1.svc (0/1, need 1)\nNew primary confirmed: vk-1.svc'
      End

      It "waits through a 30s TILT and stops at two committed Sentinels out of three"
        SENTINEL_POD_FQDN_LIST=s0,,s1,s2
        valkey-cli() {
          echo "$SECONDS $3" >> "$calls"
          if (( SECONDS >= 30 )) && [ "$3" != s2 ]; then
            printf 'flags\nmaster\nrunid\ncafe\n'
          elif [ "$3" = s0 ]; then
            printf 'flags\nmaster,failover_in_progress,coordinated_failover\nrunid\ndead\n'
          elif [ "$3" = s2 ] && (( SECONDS >= 27 )); then
            echo "connection failed" >&2
            return 124
          else
            printf 'flags\nmaster\nrunid\ndead\n'
          fi
        }
        When call wait_for_new_master "" vk-0.svc
        The status should be success
        The variable SECONDS should eq 30
        The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (0/3, need 2)"
        The stdout should end with "New primary confirmed: vk-1.svc"
        The stderr should eq ""
        The contents of file "$calls" should end with $'27 s2\n30 s0\n30 s1'
      End

      It "confirms the primary without asking for replicas left behind after scale-in"
        valkey-cli() {
          echo "$*" >> "$calls"
          printf 'flags\nmaster\nrunid\ncafe\nnum-slaves\n3\n'
        }
        When call wait_for_new_master "" vk-0.svc
        The status should be success
        The variable SECONDS should eq 0
        The stdout should eq "New primary confirmed: vk-1.svc"
        The contents of file "$calls" should eq "--no-auth-warning -h s0 -p 26379 --raw SENTINEL MASTER vk"
      End

      It "fails closed after 300s without configured Sentinels"
        SENTINEL_POD_FQDN_LIST=""
        When call wait_for_new_master "" vk-0.svc
        The status should eq 1
        The variable SECONDS should eq 300
        The stderr should include "WARNING: no configured Sentinels available to confirm new primary vk-1.svc"
        The stderr should end with "WARNING: could not confirm new primary within 300s"
        The stdout should eq ""
      End

      Parameters
        switching $'flags\nmaster,failover_in_progress\nrunid\ncafe'
        s_down    $'flags\ns_down,master\nrunid\ncafe'
        o_down    $'flags\no_down,master\nrunid\ncafe'
        denied    '-NOAUTH Authentication required'
        truncated $'flags\nmaster\nrunid\ncafe\nip'
      End
      It "times out on a persistent $1 reply"
        reply=$2
        valkey-cli() { echo "$reply"; }
        When call wait_for_new_master "" vk-0.svc
        The status should eq 1
        The variable SECONDS should eq 300
        The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (0/1, need 1)"
        The stdout should not include "New primary confirmed"
        The stderr should eq "WARNING: could not confirm new primary within 300s"
      End
    End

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

  Describe "switchover_with_sentinel() — Sentinel quorum"
    setup_quorum() {
      unset SECONDS VALKEY_CLI_TLS_ARGS SENTINEL_PASSWORD VALKEY_DEFAULT_PASSWORD
      SECONDS=0
      VALKEY_COMPONENT_NAME=vk
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
      KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
      SENTINEL_POD_FQDN_LIST=s0,s1
      calls="$SHELLSPEC_TMPBASE/quorum-calls"
      promoted="$SHELLSPEC_TMPBASE/quorum-promoted"
      : > "$calls"
      : > "$promoted"
      tilt_s0=0 commit_at=3 scenario=""
    }
    Before "setup_quorum"

    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
    monotonic_cs() { echo 0; }

    # Data roles flip on dispatch (or discovery of an in-flight failover).
    # Sentinel's master view follows independently at commit_at.
    valkey-cli() {
      local host=$3 primary=vk-0.svc id=dead flags=master priority=25
      shift 5
      echo "$SECONDS $host $*" >> "$calls"
      if [ -s "$promoted" ]; then primary=vk-1.svc; fi
      case "$*" in
        "--raw INFO replication")
          if [ "$host" = "$primary" ]; then echo role:master; else echo role:slave; fi ;;
        "--raw INFO server")
          if [ "$host" = vk-1.svc ]; then echo run_id:cafe; else sentinel_info 9.0.9; fi ;;
        "--raw INFO sentinel") sentinel_tilt_info "$host" ;;
        "--raw CONFIG GET replica-priority")
          if grep -q " $host CONFIG SET replica-priority 1$" "$calls"; then priority=1; fi
          printf 'replica-priority\n%s\n' "$priority" ;;
        "CONFIG SET replica-priority "*) echo OK ;;
        "--raw SENTINEL REPLICAS vk")
          printf 'name\nvk-1.svc:6379\nflags\nslave\nrunid\ncafe\nslave-priority\n1\nmaster-link-status\nok\ninfo-refresh\n5\nlast-ping-reply\n5\nlast-ok-ping-reply\n5\n' ;;
        "SENTINEL FAILOVER vk COORDINATED") echo yes > "$promoted"; echo OK ;;
        "--raw SENTINEL MASTER vk")
          if [ "$primary" = vk-0.svc ]; then
            if [ "$tilt_s0" = 1 ] && [ "$host" = s0 ]; then
              flags=master,failover_in_progress,coordinated_failover
              echo yes > "$promoted"
            fi
          elif [ "$scenario" = minority ] && [ "$host" != s0 ]; then
            return 124
          elif (( SECONDS >= commit_at )); then
            id=cafe
          elif [ "$scenario" = reconnect ]; then
            if (( SECONDS == 0 )); then flags=master,disconnected; id=cafe; else id=""; fi
          fi
          printf 'flags\n%s\nrunid\n%s\nnum-slaves\n1\n' "$flags" "$id" ;;
        *) return 1 ;;
      esac
    }

    It "waits for reconnection and runid refresh after a coordinated switch-master"
      scenario=reconnect commit_at=6
      When call switchover_with_sentinel vk-1.svc
      The status should be success
      The variable SECONDS should eq 6
      The stdout should include "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
      The line 3 of stdout should eq "Waiting for Sentinel quorum to commit vk-1.svc (0/2, need 2)"
      The line 4 of stdout should eq "Waiting for Sentinel quorum to commit vk-1.svc (0/2, need 2)"
      The stdout should end with "New primary confirmed: vk-1.svc"
      The contents of file "$calls" should end with $'6 s1 --raw SENTINEL MASTER vk\n6 vk-0.svc CONFIG SET replica-priority 25\n6 vk-1.svc CONFIG SET replica-priority 25'
    End

    It "times out with only one of three Sentinels reachable and restores the original priorities"
      SENTINEL_POD_FQDN_LIST=s0,s1,s2
      scenario=minority commit_at=0
      When call switchover_with_sentinel vk-1.svc
      The status should eq 1
      The variable SECONDS should eq 300
      The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (1/3, need 2)"
      The stdout should not include "New primary confirmed"
      The stderr should eq "WARNING: could not confirm new primary within 300s"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should end with $'297 s2 --raw SENTINEL MASTER vk\n300 vk-0.svc CONFIG SET replica-priority 25\n300 vk-1.svc CONFIG SET replica-priority 25'
    End

    Context "when tilted s0 reports an in-flight failover"
      Parameters:value vk-1.svc ""
      It "waits for both Sentinels without redispatch for candidate '$1'"
        tilt_s0=1
        When call switchover_with_sentinel "$1"
        The status should be success
        The variable SECONDS should eq 3
        The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (0/2, need 2)"
        The stdout should end with "New primary confirmed: vk-1.svc"
        if [ -n "$1" ]; then
          The stderr should include "failover already in progress on s0"
        fi
        The value "$(grep ' s[01] ' "$calls")" should eq $'0 s0 --raw INFO server\n0 s0 --raw INFO sentinel\n0 s0 --raw SENTINEL MASTER vk\n0 s0 --raw SENTINEL MASTER vk\n0 s1 --raw SENTINEL MASTER vk\n3 s0 --raw SENTINEL MASTER vk\n3 s1 --raw SENTINEL MASTER vk'
      End
    End

    Context "when a retry observes the new master before Sentinel commits"
      Parameters
        targeted    vk-1.svc vk-0.svc
        no-current  vk-1.svc ''
        same-pod    vk-1.svc vk-1.other.svc
        untargeted  ''       vk-0.svc
      End
      It "waits for both Sentinels to commit ($1)"
        echo yes > "$promoted"
        KB_SWITCHOVER_CURRENT_FQDN=$3
        When call switchover_with_sentinel "$2"
        The status should be success
        The variable SECONDS should eq 3
        The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (0/2, need 2)"
        The stdout should end with "New primary confirmed: vk-1.svc"
        if [ -n "$2" ]; then
          The stderr should include "idempotent"
        fi
        The contents of file "$calls" should not include FAILOVER
        The contents of file "$calls" should not include CONFIG
      End

      It "fails on a persistently stale view ($1)"
        echo yes > "$promoted"
        KB_SWITCHOVER_CURRENT_FQDN=$3 commit_at=300
        When call switchover_with_sentinel "$2"
        The status should eq 1
        The variable SECONDS should eq 300
        The stdout should include "Waiting for Sentinel quorum to commit vk-1.svc (0/2, need 2)"
        The stdout should not include "New primary confirmed"
        The stderr should include "WARNING: could not confirm new primary within 300s"
        The contents of file "$calls" should not include FAILOVER
        The contents of file "$calls" should not include CONFIG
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
        local host=$3
        shift 5
        echo "$host $*" >> "$calls"
        case "$*" in
          "--raw INFO server")
            if [ "$host" = vk-1.svc ]; then echo run_id:cafe; else sentinel_info 9.2.2; fi ;;
          "--raw INFO sentinel") sentinel_tilt_info "$host" ;;
          "--raw SENTINEL MASTER vk") printf 'flags\nmaster\nrunid\ncafe\nnum-slaves\n1\n' ;;
          "--raw INFO replication") printf 'role:master\nslave0:ip=vk-2.svc,port=6379\n' ;;
          "--raw SENTINEL REPLICAS vk") printf 'name\nvk-2.svc:6379\nflags\nslave\nrunid\nabcd\nslave-priority\n100\nmaster-link-status\nok\nrole-reported\nslave\n' ;;
          *) echo OK ;;
        esac
      }

      It "checks both Sentinels without dispatch after the old primary steps down"
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should eq $'Old primary vk-0.svc already stepped down; verifying without dispatch\nNew primary confirmed: vk-1.svc'
        The contents of file "$calls" should eq $'role vk-0.svc\nrole vk-1.svc\nrole vk-0.svc\nvk-1.svc --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns1 --raw SENTINEL MASTER vk'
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

      Context "when the old primary has not been confirmed as a replica"
        Parameters:value master offline "" no-fqdn
        It "probes Sentinel and dispatches normally for '$1'"
          current_role=$1 primary=vk-0.svc
          expected_probe=$'role vk-0.svc\n'
          if [ "$1" = no-fqdn ]; then
            KB_SWITCHOVER_CURRENT_FQDN=""
            expected_probe=$'role vk-0.svc\nrole vk-1.svc\n'
            primary=vk-1.svc
          fi
          wait_for_new_master() { echo verify >> "$calls"; }
          When call switchover_with_sentinel ""
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
          The contents of file "$calls" should eq "$expected_probe"$'s0 --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk\n'"$primary"$' --raw INFO replication\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk COORDINATED\nverify'
        End
      End
    End

    check_sentinel_not_tilted() { return 0; }
    sentinel_failover_mode() { return 0; }
    check_sentinel_untargeted_ready() { return 0; }

    Context "when no candidate specified — skips priority bias and delegates directly to Sentinel"
      It "calls execute_sentinel_failover without setting any replica priority"
        priority_set_called=""
        set_replica_priority() { priority_set_called="yes"; return 0; }
        execute_sentinel_failover() { echo "OK"; return 0; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "OK"
        The variable priority_set_called should eq ""
      End
    End

    Context "when no candidate and execute_sentinel_failover fails — no priority restore, returns failure"
      It "returns failure without calling set_replica_priority"
        priority_set_called=""
        set_replica_priority() { priority_set_called="yes"; return 0; }
        unset SECONDS
        SECONDS=0
        sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
        execute_sentinel_failover() { return 1; }
        wait_for_new_master() { return 0; }
        When call switchover_with_sentinel ""
        The status should be failure
        The stderr should include "within 45s"
        The variable SECONDS should eq 45
        The variable priority_set_called should eq ""
      End
    End

    Context "when no candidate is specified and the FAILOVER outcome is unknown"
      Parameters:value 0 1
      It "verifies any new master except the old one and returns the verification status ($1)"
        verify_rc=$1
        verified=""
        execute_sentinel_failover() { return 2; }
        wait_for_new_master() { verified="$#:$1:$2"; return "$verify_rc"; }
        When call switchover_with_sentinel ""
        The status should eq "$verify_rc"
        The variable verified should eq "2::$KB_SWITCHOVER_CURRENT_FQDN"
        if [ "$verify_rc" -ne 0 ]; then
          The stderr should include "no new primary confirmed"
        fi
      End
    End

    Context "when no candidate and wait_for_new_master fails — returns failure"
      It "propagates wait_for_new_master failure instead of ignoring it"
        set_replica_priority() { return 0; }
        execute_sentinel_failover() { return 0; }
        wait_for_new_master() { return 1; }
        When call switchover_with_sentinel ""
        The status should be failure
        The stderr should include "no new primary confirmed"
      End
    End
  End

  Describe "read-only gate for untargeted Sentinel failover"
    setup_gate() {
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
      view=clean clear_at=45 version=9.2.2
      host1=vk-1.svc port1=6379 name1=vk-1.svc:6379 second=vk-10.svc
      p1=100 p2=100 offset1=58 offset2=97 runid1=cafe
    }
    Before "setup_gate"

    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
    get_role() {
      local primary=vk-0.svc
      if [ -s "$winner" ]; then
        read -r primary < "$winner"
        echo "verify $1" >> "$calls"
      fi
      if [ "$1" = "$primary" ]; then echo master; else echo slave; fi
    }
    replica() {
      printf 'name\n%s\nrunid\n%s\nslave-priority\n%s\nflags\n%s\n' "$1" "$2" "$3" "${4-slave}"
      printf 'role-reported\nslave\nmaster-link-status\n%s\n' "${5-ok}"
    }
    # Only s0 has stale state. Its view converges after the simulated prune.
    valkey-cli() {
      local host=$3 snapshot=$view count=2 flags=master
      local first=$name1 id=$runid1
      shift 5
      echo "$host $*" >> "$calls"
      if [ "$host" = s1 ] || (( SECONDS >= clear_at )); then snapshot=clean; fi
      if [ "$view" = single ]; then count=1; fi
      case "$snapshot" in
        ghost|single|demoted|missing-port|broken-link) first=vk-3.svc:6379 ;;
        duplicate) id=beef ;;
      esac
      case "$*" in
        "--raw INFO server")
          case "$host" in
            vk-1.svc) echo "run_id:$runid1" ;;
            "$second") echo run_id:beef ;;
            *) sentinel_info "$version" ;;
          esac ;;
        "--raw INFO sentinel") sentinel_tilt_info "$host" ;;
        "--raw SENTINEL MASTER vk")
          if [ -s "$winner" ]; then
            if [ "$(<"$winner")" = "$second" ]; then id=beef; else id=$runid1; fi
            printf 'flags\nmaster\nrunid\n%s\nnum-slaves\n%s\n' "$id" "$count"
            return
          fi
          case "$snapshot" in
            switching) flags=master,failover_in_progress; echo "$second" > "$winner" ;;
            malformed-master) echo flags; return ;;
            partial-master) printf 'flags\nmaster,failover_in_progress\n'; return 124 ;;
            down) flags=s_down,master ;;
            truncated) count=3 ;;
          esac
          printf 'flags\n%s\nrunid\ndead\nnum-slaves\n%s\n' "$flags" "$count" ;;
        "--raw INFO replication")
          [ "$host" = vk-0.svc ] || return 1
          if [ "$view" = demoted ] && (( SECONDS > 0 )); then
            echo "$second" > "$winner"
            echo role:slave
            return
          fi
          printf 'role:master\r\nslave0:ip=%s,port=%s,state=online\r\n' "$host1" "$port1"
          if [ "$view" != single ]; then printf 'slave1:ip=%s,port=6379,state=online\r\n' "$second"; fi
          case "$snapshot" in
            error) echo "-NOAUTH Authentication required" ;;
            roles) echo role:slave ;;
            missing-port) echo "slave2:ip=vk-3.svc,state=online" ;;
          esac ;;
        "--raw SENTINEL REPLICAS vk")
          case "$snapshot" in
            disconnected) replica vk-3.svc:6379 "$id" "$p1" slave,disconnected ;;
            broken-link) replica "$first" "$id" "$p1" slave err ;;
            sdown) replica vk-3.svc:6379 "" 1 s_down,slave ;;
            odown) replica vk-3.svc:6379 beef 1 o_down,slave ;;
            never) replica vk-3.svc:6379 "$id" 0 ;;
            empty-id) replica "$name1" "" "$p1" ;;
            empty-flags) replica "$first" "$id" "$p1" "" ;;
            repeated-field) replica "$first" "$id" "$p1"; printf 'runid\n%s\n' "$id" ;;
            *) replica "$first" "$id" "$p1" ;;
          esac
          if [ "$view" != single ]; then replica "$second:6379" beef "$p2"; fi ;;
        "SENTINEL FAILOVER vk COORDINATED"|"SENTINEL FAILOVER vk")
          # Simulate native selection by priority, descending offset, then runid.
          {
            case "$snapshot" in
              sdown|odown|disconnected|never) ;;
              *) echo "$p1 $offset1 $id ${first%:*}" ;;
            esac
            if [ "$view" != single ]; then echo "$p2 $offset2 beef $second"; fi
          } | awk '$1 > 0' | sort -k1,1n -k2,2nr -k3,3 | awk 'NR == 1 {print $4}' > "$winner"
          if [ "$view" = unknown ]; then return 124; fi
          echo OK ;;
        *) return 1 ;;
      esac
    }

    Context "U1 preserves native selection"
      Parameters
        equal 9.2.2 100 58 97
        priority 9.2.2 20 97 58
        legacy 8.1.8 100 58 97
      End
      It "checks $1"
        version=$2 p2=$3 offset1=$4 offset2=$5
        When call switchover_with_sentinel ""
        The status should be success
        The variable SECONDS should eq 0
        The stdout should include "vk-10.svc"
        The contents of file "$winner" should eq vk-10.svc
        The contents of file "$calls" should end with $'verify vk-0.svc\nvk-10.svc --raw INFO server\ns0 --raw SENTINEL MASTER vk'
        The contents of file "$calls" should not include CONFIG
        The value "$(grep -c 'INFO replication' "$calls")" should eq 1
        if [ "$1" = legacy ]; then
          The stderr should include "mode=legacy"
          The value "$(grep FAILOVER "$calls")" should eq "s0 SENTINEL FAILOVER vk"
        else
          The value "$(grep FAILOVER "$calls")" should eq "s0 SENTINEL FAILOVER vk COORDINATED"
        fi
      End
    End

    It "U2 accepts a new replica missing from the old primary's pod list"
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
      second=vk-2.svc offset1=120
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should include "vk-1.svc"
      The variable SECONDS should eq 0
      The contents of file "$calls" should not include CONFIG
      The value "$(grep -c FAILOVER "$calls")" should eq 1
    End

    Context "U2/U3 waits for prune despite the stale pod list"
      Parameters:value duplicate ghost disconnected single
      It "checks $1"
        view=$1 clear_at=20
        VALKEY_POD_FQDN_LIST+=,vk-3.svc
        if [ "$view" = single ]; then VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc; fi
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "accepted by s0"
        The stderr should include "reports aliased replica"
        The variable SECONDS should eq 20
        The contents of file "$calls" should not include CONFIG
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
    End

    It "verifies untargeted failover already in progress on tilted s0 without dispatch"
      SENTINEL_POD_FQDN_LIST=s0,s1
      tilt_s0=1 view=switching
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should eq "New primary confirmed: vk-10.svc"
      The stderr should eq ""
      The contents of file "$calls" should end with $'verify vk-10.svc\nverify vk-0.svc\nvk-10.svc --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns1 --raw SENTINEL MASTER vk'
      The contents of file "$calls" should not include FAILOVER
      The value "$(grep '^s1 ' "$calls")" should eq "s1 --raw SENTINEL MASTER vk"
      The contents of file "$calls" should not include REPLICAS
    End

    Context "untargeted switchover with confirmed TILT"
      Parameters
        1 clean
        2 clean
        1 malformed-master
        1 partial-master
      End
      It "checks only MASTER on tilted s0 before dispatching to s1 ($1 $2)"
        SENTINEL_POD_FQDN_LIST=s0,s1
        tilt_s0=$1 view=$2
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should eq $'Sentinel FAILOVER accepted by s1 (mode=coordinated)\nNew primary confirmed: vk-10.svc'
        The stderr should eq "WARNING: Sentinel s0 is in TILT, skipping"
        The value "$(grep -E '^s0 |FAILOVER' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns0 --raw SENTINEL MASTER vk\ns1 SENTINEL FAILOVER vk COORDINATED\ns0 --raw SENTINEL MASTER vk'
      End
    End

    Context "untargeted switchover with invalid INFO sentinel"
      Parameters:value 00 timeout partial denied empty missing duplicate mixed
      It "only reads MASTER on s0 after dispatch when INFO is invalid ($1)"
        SENTINEL_POD_FQDN_LIST=s0,s1
        tilt_s0=$1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "FAILOVER accepted by s1"
        The stderr should eq ""
        The value "$(grep -E '^s0 |FAILOVER' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns1 SENTINEL FAILOVER vk COORDINATED\ns0 --raw SENTINEL MASTER vk'
      End
    End

    It "rechecks TILT with cached versions when only s0 recovers on the next pass"
      SENTINEL_POD_FQDN_LIST=s0,s1
      tilt_s0=1 tilt_s1=1
      sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); tilt_s0=0; }
      When call switchover_with_sentinel ""
      The status should be success
      The stdout should include "FAILOVER accepted by s0"
      The stderr should include "s0 is in TILT"
      The stderr should include "s1 is in TILT"
      The value "$(grep '^s[01] --raw INFO' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw INFO sentinel\ns1 --raw INFO server\ns1 --raw INFO sentinel\ns0 --raw INFO sentinel'
      The value "$(grep FAILOVER "$calls")" should eq "s0 SENTINEL FAILOVER vk COORDINATED"
    End

    Context "U3 immediately dispatches only to the clean Sentinel"
      Parameters:value ghost down
      It "checks $1"
        view=$1 SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "accepted by s1"
        if [ "$view" = ghost ]; then
          The stderr should include "s0 reports aliased replica"
        fi
        The variable SECONDS should eq 0
        The contents of file "$calls" should not include CONFIG
        The value "$(grep FAILOVER "$calls")" should eq "s1 SENTINEL FAILOVER vk COORDINATED"
      End
    End

    Context "U4/U5 fails closed after 45s"
      Parameters:value duplicate ghost all-zero
      It "checks $1"
        view=$1
        if [ "$view" = all-zero ]; then p1=0 p2=0; fi
        When call switchover_with_sentinel ""
        The status should eq 1
        The variable SECONDS should eq 45
        if [ "$view" != all-zero ]; then
          The stderr should include "WARNING: s0 reports aliased replica"
          The stderr should include "waiting for Sentinel prune"
        fi
        The stderr should include "ERROR: no Sentinel without aliased replicas confirmed and accepted untargeted FAILOVER within 45s"
        The contents of file "$calls" should not include CONFIG
        The contents of file "$calls" should not include FAILOVER
      End
    End

    Context "U5 broken-link alias can win by offset or runid"
      Parameters
        9.2.2 120 cafe
        8.1.8 120 cafe
        9.2.2 97 aaaa
        8.1.8 97 aaaa
      End
      It "rejects a persistent alias on $1 (offset $2, runid $3)"
        view=broken-link version=$1 offset1=$2 runid1=$3
        When call switchover_with_sentinel ""
        The status should eq 1
        The variable SECONDS should eq 45
        The stderr should include "reports aliased replica vk-3.svc:6379"
        The stderr should include "within 45s"
        The contents of file "$calls" should not include CONFIG
        The contents of file "$calls" should not include FAILOVER
      End
    End

    Context "U5 broken-link alias disappears after prune"
      Parameters:value 9.2.2 8.1.8
      It "dispatches once after prune on $1"
        view=broken-link version=$1 offset1=120 clear_at=20
        When call switchover_with_sentinel ""
        The status should be success
        The variable SECONDS should eq 20
        The stderr should include "reports aliased replica vk-3.svc:6379"
        The stdout should include "accepted by s0"
        The contents of file "$winner" should eq vk-1.svc
        The contents of file "$calls" should not include CONFIG
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
    End

    Context "U5 handles advertised addresses, ineligible aliases and lost replies"
      Parameters:value ipv4 ipv6 elb sdown odown never unknown
      It "checks $1"
        view=$1
        case "$view" in
          ipv4) host1=10.0.0.2 port1=31111 name1=10.0.0.2:31111 ;;
          ipv6) host1=2001:db8::2 port1=31111 name1="[2001:db8::2]:31111" ;;
          elb) host1=abc.elb.amazonaws.com name1=abc.elb.amazonaws.com:6379 ;;
          unknown) SENTINEL_POD_FQDN_LIST=s0,s1 ;;
        esac
        When call switchover_with_sentinel ""
        The status should be success
        The variable SECONDS should eq 0
        The stdout should include "vk-10.svc"
        if [ "$view" = unknown ]; then
          The stderr should include "outcome unknown"
        fi
        The contents of file "$calls" should not include CONFIG
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
    End

    Context "U5 verifies a concurrent failover without dispatch"
      Parameters:value switching demoted
      It "checks $1"
        view=$1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "vk-10.svc"
        if [ "$view" = demoted ]; then
          The stderr should include "aliased replica"
          The variable SECONDS should eq 1
        else
          The contents of file "$calls" should not include "INFO replication"
        fi
        The contents of file "$calls" should not include CONFIG
        The contents of file "$calls" should not include FAILOVER
      End
    End

    Context "U5 retries an incomplete snapshot on the next tick"
      Parameters:value truncated empty-id empty-flags repeated-field error roles missing-port
      It "checks $1"
        view=$1 clear_at=1
        When call switchover_with_sentinel ""
        The status should be success
        The stdout should include "accepted by s0"
        The variable SECONDS should eq 1
        if [ "$view" = truncated ]; then
          The stderr should include "reports 3 replicas but lists 2"
        fi
        if [ "$view" = missing-port ]; then
          The stderr should include "aliased replica"
        fi
        The contents of file "$calls" should not include CONFIG
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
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
