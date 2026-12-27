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

  switchover_script="../scripts/switchover.sh"
  CLI_LOG="${PWD}/valkey-cli-switchover-mock.log"

  # ── valkey-cli mock ─────────────────────────────────────────────────────
  # Calls are appended to $CLI_LOG: the script invokes valkey-cli inside
  # command substitutions, so only a file survives the subshell.
  #   MOCK_ROLE               default role answered by `info replication`
  #   MOCK_ROLE_OVERRIDES     "host=role,host=role" per-host role
  #   MOCK_PRIORITIES         default replica-priority
  #   MOCK_PRIORITY_OVERRIDES "host=prio,host=prio"
  #   MOCK_CONFIG_SET_FAIL / MOCK_FAILOVER_FAIL  make those answers fail
  sentinel_info() {
    case "$1" in
      timeout) return 124 ;;
      partial) printf 'valkey_version:9.2.2\r\n'; return 1 ;;
      denied) printf '# Server\r\nNOAUTH Authentication required.\r\n' ;;
      empty) return 0 ;;
      malformed) echo 'unexpected reply' ;;
      duplicate) printf 'valkey_version:9.2.2\r\nvalkey_version:9.2.2\r\n' ;;
      missing) printf '# Server\r\nredis_version:7.2.4\r\n' ;;
      redis-only) printf 'redis_version:9.2.2\r\n' ;;
      *) printf '# Server\r\nredis_version:7.2.4\r\nvalkey_version:%s\r\n' "$1" ;;
    esac
  }

  host_of_args() {
    printf '%s' "${1}" | sed -E 's/.*-h ([^ ]+).*/\1/'
  }

  override_for_host() {
    local csv="${1}" host="${2}" entry
    [ -n "${csv}" ] || return 1
    local IFS=','
    for entry in ${csv}; do
      if [ "${entry%%=*}" = "${host}" ]; then
        printf '%s' "${entry#*=}"
        return 0
      fi
    done
    return 1
  }

  valkey-cli() {
    printf '%s\n' "$*" >> "${CLI_LOG}"
    local args="$*" host role prio
    host="$(host_of_args "${args}")"
    case "${args}" in
      *"info replication"*|*"--raw INFO replication"*)
        role="$(override_for_host "${MOCK_ROLE_OVERRIDES:-}" "${host}")" || role="${MOCK_ROLE:-}"
        [ -n "${role}" ] && printf 'role:%s\n' "${role}"
        ;;
      *"-p $SENTINEL_SERVICE_PORT "*"--raw INFO server")
        sentinel_info 9.2.2
        ;;
      *"--raw INFO server"*)
        printf 'run_id:cafe\r\n'
        ;;
      *"CONFIG GET replica-priority"*)
        prio="$(override_for_host "${MOCK_PRIORITY_OVERRIDES:-}" "${host}")" || prio="${MOCK_PRIORITIES-100}"
        printf 'replica-priority\n%s\n' "${prio}"
        ;;
      *"CONFIG SET replica-priority "*)
        if [ "${MOCK_CONFIG_SET_FAIL:-}" = "1" ]; then
          printf '(error) ERR CONFIG SET failed\n'
        else
          printf 'OK\n'
        fi
        ;;
      *"SENTINEL FAILOVER"*)
        if [ "${MOCK_FAILOVER_FAIL:-}" = "1" ]; then
          printf '(error) ERR No such master with that name\n'
        else
          printf 'OK\n'
        fi
        ;;
      *)
        printf 'OK\n'
        ;;
    esac
  }

  env_setup() {
    export SERVICE_PORT="6379"
    export COMPONENT_REPLICAS="3"
    export KB_SWITCHOVER_ROLE="primary"
    export VALKEY_POD_FQDN_LIST="valkey-0.h,valkey-1.h,valkey-2.h"
    export VALKEY_COMPONENT_NAME="mycluster-valkey"
    export SENTINEL_COMPONENT_NAME="mycluster-valkey-sentinel"
    export SENTINEL_POD_FQDN_LIST="sentinel-0.h,sentinel-1.h"
    export SENTINEL_SERVICE_PORT="26379"
    export KB_SWITCHOVER_CURRENT_FQDN="valkey-0.h"
    export KB_SWITCHOVER_CANDIDATE_FQDN="valkey-2.h"
    unset VALKEY_DEFAULT_PASSWORD
    unset VALKEY_CLI_TLS_ARGS
    unset SENTINEL_PASSWORD
  }
  Before "env_setup"

  reset_state() {
    : > "${CLI_LOG}"
    unset MOCK_ROLE MOCK_ROLE_OVERRIDES MOCK_PRIORITIES MOCK_PRIORITY_OVERRIDES
    unset MOCK_CONFIG_SET_FAIL MOCK_FAILOVER_FAIL
    _cli=()
    _orig_prio_fqdns=()
    _orig_prio_values=()
    _biased_indices=()
  }
  Before "reset_state"

  init() {
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f "${common_library_file}" "${CLI_LOG}"
  }
  AfterAll "cleanup"

  # run_and_show_calls <cmd> [args...] — run it in this shell, then print the
  # recorded valkey-cli calls.  The command's exit status is propagated: a
  # trailing `cat` must not turn a failure into success.
  run_and_show_calls() {
    local rc=0
    "$@" || rc=$?
    echo "── recorded cli calls ──"
    cat "${CLI_LOG}"
    return "${rc}"
  }

  # ══ valkey_role() ═══════════════════════════════════════════════════════
  Describe "valkey_role()"
    It "returns 'master' for a primary"
      export MOCK_ROLE="master"
      When call valkey_role "valkey-0.h"
      The status should be success
      The stdout should eq "master"
    End

    It "returns 'slave' for a replica"
      export MOCK_ROLE="slave"
      When call valkey_role "valkey-1.h"
      The status should be success
      The stdout should eq "slave"
    End

    It "returns nothing when the pod does not answer"
      export MOCK_ROLE=""
      When call valkey_role "valkey-1.h"
      The status should be failure
      The stdout should eq ""
    End

    It "discards partial INFO output when the command times out"
      valkey-cli() { echo "role:master"; return 124; }
      When call valkey_role "valkey-1.h"
      The status should be failure
      The stdout should eq ""
    End
  End

  # ══ build_cli() / sentinel_cli_for() ════════════════════════════════════
  Describe "build_cli()"
    It "uses the data port and no auth when no password is set"
      build_cli_string() { build_cli "valkey-0.h"; printf '%s' "${_cli[*]}"; }
      When call build_cli_string
      The status should be success
      The stdout should include "-h valkey-0.h -p 6379"
      The stdout should not include "-a "
    End

    It "appends the password and the TLS args built by the component vars"
      export VALKEY_DEFAULT_PASSWORD="datapass"
      export VALKEY_CLI_TLS_ARGS="--tls --cacert /etc/pki/tls/ca.crt"
      build_cli_string() { build_cli "valkey-0.h"; printf '%s' "${_cli[*]}"; }
      When call build_cli_string
      The status should be success
      The stdout should include "-a datapass"
      The stdout should include "--tls --cacert /etc/pki/tls/ca.crt"
    End
  End

  Describe "sentinel_cli_for()"
    It "targets the Sentinel port with the Sentinel password"
      export SENTINEL_PASSWORD="sentinelpass"
      sentinel_cli_string() { sentinel_cli_for "sentinel-0.h"; printf '%s' "${_sentinel_cli[*]}"; }
      When call sentinel_cli_string
      The status should be success
      The stdout should include "-h sentinel-0.h -p 26379"
      The stdout should include "-a sentinelpass"
    End

    It "honours a custom Sentinel port"
      export SENTINEL_SERVICE_PORT="26380"
      sentinel_cli_string() { sentinel_cli_for "sentinel-0.h"; printf '%s' "${_sentinel_cli[*]}"; }
      When call sentinel_cli_string
      The status should be success
      The stdout should include "-p 26380"
    End
  End

  # ══ valkey_kernel_status() ══════════════════════════════════════════════
  Describe "valkey_kernel_status()"
    It "returns the single primary"
      export MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-1.h=slave,valkey-2.h=slave"
      When call valkey_kernel_status
      The status should be success
      The stdout should eq "valkey-0.h"
    End

    It "fails on a split brain (two primaries)"
      export MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-1.h=master,valkey-2.h=slave"
      When call valkey_kernel_status
      The status should be failure
      The stderr should include "multiple primaries detected"
    End

    It "fails when no pod reports master"
      export MOCK_ROLE="slave"
      When call valkey_kernel_status
      The status should be failure
      The stderr should include "no primary found"
    End

    It "skips unreachable pods"
      export MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-1.h=,valkey-2.h=slave"
      When call valkey_kernel_status
      The status should be success
      The stdout should eq "valkey-0.h"
    End
  End

  # ══ pod_fqdns_with_candidate() ══════════════════════════════════════════
  Describe "pod_fqdns_with_candidate()"
    It "appends a candidate missing from a stale pod list"
      export VALKEY_POD_FQDN_LIST="valkey-0.h,valkey-1.h"
      When call pod_fqdns_with_candidate "valkey-2.h"
      The status should be success
      The stdout should eq "valkey-0.h,valkey-1.h,valkey-2.h"
    End

    It "does not duplicate a candidate already in the list"
      When call pod_fqdns_with_candidate "valkey-2.h"
      The status should be success
      The stdout should eq "valkey-0.h,valkey-1.h,valkey-2.h"
    End
  End

  # ══ priority bias ═══════════════════════════════════════════════════════
  capture_then_bias() {
    capture_replica_priorities "$VALKEY_POD_FQDN_LIST" "valkey-2.h" "valkey-0.h" || return 1
    bias_replica_priorities "valkey-2.h" "$VALKEY_POD_FQDN_LIST"
  }

  Describe "bias_replica_priorities()"
    It "rejects a bias without any captured priorities"
      When call bias_replica_priorities "valkey-2.h" "$VALKEY_POD_FQDN_LIST"
      The status should be failure
      The contents of file "$CLI_LOG" should eq ""
    End

    It "sets the candidate to 1 and the other replicas to 100"
      When call run_and_show_calls capture_then_bias
      The status should be success
      The stdout should end with "-h valkey-2.h -p 6379 CONFIG SET replica-priority 1"
      The stdout should include "-h valkey-1.h -p 6379 CONFIG SET replica-priority 100"
    End

    It "matches the entire pod name even when another name has the same suffix"
      VALKEY_POD_FQDN_LIST="valkey-0.h,backup-valkey-2.h,valkey-2.h"
      When call capture_then_bias
      The status should be success
      The contents of file "$CLI_LOG" should include "-h backup-valkey-2.h -p 6379 CONFIG SET replica-priority 100"
      The contents of file "$CLI_LOG" should end with "-h valkey-2.h -p 6379 CONFIG SET replica-priority 1"
    End

    It "leaves a never-promote replica (priority 0) untouched"
      export MOCK_PRIORITY_OVERRIDES="valkey-1.h=0"
      When call capture_then_bias
      The status should be success
      The stdout should include "Preserving never-promote replica-priority=0 on valkey-1.h"
      The contents of file "$CLI_LOG" should not include "-h valkey-1.h -p 6379 CONFIG SET"
    End

    It "fails when a CONFIG SET does not answer OK"
      export MOCK_CONFIG_SET_FAIL="1"
      sleep() { :; }
      When call capture_then_bias
      The status should be failure
      The stderr should include "failed to apply the replica-priority bias"
      The contents of file "$CLI_LOG" should not include "-h valkey-1.h -p 6379 CONFIG SET"
    End
  End

  Describe "capture/replace/restore replica priorities"
    It "restores the captured values instead of a hardcoded 100"
      export MOCK_PRIORITY_OVERRIDES="valkey-1.h=50,valkey-2.h=20"
      capture_then_bias
      When call run_and_show_calls restore_replica_priorities
      The status should be success
      The stdout should include "Restoring replica-priorities"
      The stdout should include "CONFIG SET replica-priority 50"
      The stdout should include "CONFIG SET replica-priority 20"
    End

    It "skips a peer with a malformed original priority in both bias and restore"
      MOCK_PRIORITY_OVERRIDES="valkey-1.h=invalid"
      run_bias() {
        capture_then_bias && restore_replica_priorities
      }
      When call run_bias
      The status should be success
      The stderr should include "valkey-1.h"
      The stdout should include "Restoring replica-priorities"
      The contents of file "$CLI_LOG" should not include "-h valkey-1.h -p 6379 CONFIG SET"
    End

    It "fails if the current primary is absent from the capture list"
      When call capture_replica_priorities "valkey-1.h,valkey-2.h" "valkey-2.h" "valkey-0.h"
      The status should be failure
      The stderr should include "missing original replica-priority"
      The contents of file "$CLI_LOG" should not include "CONFIG SET"
    End
  End

  # ══ sentinel failover ═══════════════════════════════════════════════════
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

  Describe "execute_sentinel_failover()"
    It "sends only a coordinated failover for the requested master on a 9.2.2 Sentinel"
      When call execute_sentinel_failover "custom-master"
      The status should be success
      The stdout should eq "Sentinel FAILOVER accepted by sentinel-0.h (mode=coordinated)"
      The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-0.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-0.h -p 26379 SENTINEL FAILOVER custom-master COORDINATED'
    End

    It "tries only the specified Sentinel even if it refuses"
      MOCK_FAILOVER_FAIL=1
      When call execute_sentinel_failover "custom-master" "sentinel-1.h"
      The status should eq 1
      The stderr should include "rejected by sentinel-1.h: (error) ERR No such master with that name"
      The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-1.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-1.h -p 26379 SENTINEL FAILOVER custom-master COORDINATED'
    End

    It "defaults the master name to VALKEY_COMPONENT_NAME"
      When call execute_sentinel_failover
      The status should be success
      The stdout should include "mode=coordinated"
      The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-0.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-0.h -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED'
    End

    Context "when the first Sentinel does not acknowledge an untargeted FAILOVER"
      valkey-cli() {
        echo "$*" >> "$CLI_LOG"
        case "$*" in
          *"sentinel-0.h "*" --raw INFO server") [ "$scenario" != unreachable ] || return 1; sentinel_info 9.2.2 ;;
          *"sentinel-0.h "*" SENTINEL FAILOVER "*)
            [ "$scenario" != timeout ] || return 124
            echo "NOGOODSLAVE No suitable replica to promote" ;;
          *"sentinel-1.h "*" --raw INFO server") sentinel_info 9.2.2 ;;
          *"sentinel-1.h "*" SENTINEL FAILOVER "*) echo OK ;;
          *) return 1 ;;
        esac
      }

      It "skips a failed version probe and tries the second Sentinel"
        scenario=unreachable
        When call execute_sentinel_failover "mycluster-valkey"
        The status should be success
        The stdout should include "FAILOVER accepted by sentinel-1.h"
        The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-0.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-1.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-1.h -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED'
      End

      It "stops after a successful version probe and a timed-out FAILOVER"
        scenario=timeout
        When call execute_sentinel_failover "mycluster-valkey"
        The status should eq 2
        The stderr should include "outcome unknown"
        The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-0.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-0.h -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED'
      End

      It "tries the second Sentinel after an explicit rejection"
        scenario=reject
        When call execute_sentinel_failover "mycluster-valkey"
        The status should be success
        The stderr should include "rejected by sentinel-0.h: NOGOODSLAVE No suitable replica to promote"
        The stdout should include "FAILOVER accepted by sentinel-1.h"
        The contents of file "$CLI_LOG" should include "sentinel-1.h -p 26379 --raw INFO server"
      End
    End

    It "fails when every Sentinel rejects the failover"
      export MOCK_FAILOVER_FAIL="1"
      When call execute_sentinel_failover "mycluster-valkey"
      The status should eq 1
      The stderr should include "all Sentinel FAILOVER attempts failed"
      The contents of file "$CLI_LOG" should eq $'--no-auth-warning -h sentinel-0.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-0.h -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED\n--no-auth-warning -h sentinel-1.h -p 26379 --raw INFO server\n--no-auth-warning -h sentinel-1.h -p 26379 SENTINEL FAILOVER mycluster-valkey COORDINATED'
    End

    Context "when selecting the failover mode"
      setup_failover() {
        SENTINEL_POD_FQDN_LIST=s0,s1
        first_reply=OK
        first_rc=0
        version=9.2.2
        legacy_reply=OK
        legacy_rc=0
      }
      Before "setup_failover"

      valkey-cli() {
        local host=$3
        shift 5 # --no-auth-warning -h HOST -p PORT
        echo "$host $*" >> "$CLI_LOG"
        echo "TLS diagnostic" >&2
        case "$host $*" in
          "s0 --raw INFO server") sentinel_info "$version" ;;
          "s1 --raw INFO server") sentinel_info 9.2.2 ;;
          "s0 SENTINEL FAILOVER vk COORDINATED")
            printf '%s\r\n' "$first_reply"; return "$first_rc" ;;
          "s0 SENTINEL FAILOVER vk") printf '%s\r\n' "$legacy_reply"; return "$legacy_rc" ;;
          "s1 SENTINEL FAILOVER vk COORDINATED") printf 'OK\r\n' ;;
          *) return 1 ;;
        esac
      }

      Context "with a fixed Sentinel version"
        Parameters:value 9.0.5 9.0.9 9.1.1 9.1.5 9.2.2 10.0.0
        It "dispatches once in coordinated mode for Sentinel $1"
          version=$1
          When call execute_sentinel_failover vk
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
          The stderr should eq ""
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.0.1 9.0.4 9.1.0 8.0.9 8.1.3 8.1.8 missing redis-only 9.1.0-rc1 9.0.5-rc1 9.2.2-dev dev
        It "dispatches once in legacy mode for Sentinel $1"
          version=$1
          When call execute_sentinel_failover vk
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s0 (mode=legacy)"
          The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
        End
      End

      Context "with a failed Sentinel probe"
        Parameters:value timeout partial denied empty malformed duplicate
        It "skips a failed INFO server ($1) without dispatching to s0"
          version=$1
          When call execute_sentinel_failover vk
          The status should be success
          The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      It "fails without dispatch if no Sentinel can be classified"
        version=denied
        SENTINEL_POD_FQDN_LIST=s0
        When call execute_sentinel_failover vk
        The status should eq 1
        The stderr should eq "ERROR: all Sentinel FAILOVER attempts failed"
        The contents of file "$CLI_LOG" should eq "s0 --raw INFO server"
      End

      Context "when the legacy command is rejected"
        Parameters:value "ERR wrong number of arguments" "OK extra" ""
        It "rejects '$1' on the selected Sentinel without another attempt"
          version=8.1.8
          legacy_reply=$1
          When call execute_sentinel_failover vk s0
          The status should eq 1
          The stdout should eq ""
          The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $legacy_reply"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
        End
      End

      It "tries the next Sentinel in coordinated mode after an explicit legacy rejection"
        version=8.1.8
        legacy_reply=-NOGOODSLAVE
        When call execute_sentinel_failover vk
        The status should be success
        The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $legacy_reply"
        The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
        The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
      End

      Context "when coordinated failover is rejected"
        Parameters:value "ERR wrong number of arguments" -NOGOODPRIMARY -NOGOODSLAVE "" "OK extra"
        It "fails on the selected Sentinel without fallback for '$1'"
          first_reply=$1
          When call execute_sentinel_failover vk s0
          The status should eq 1
          The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $first_reply"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End

        It "tries the next Sentinel in coordinated mode for '$1' without a target"
          first_reply=$1
          When call execute_sentinel_failover vk
          The status should be success
          The stderr should eq "WARNING: Sentinel FAILOVER rejected by s0: $first_reply"
          The stdout should eq "Sentinel FAILOVER accepted by s1 (mode=coordinated)"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED\ns1 --raw INFO server\ns1 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "when the FAILOVER outcome is unknown"
        Parameters
          1 "" "returned no reply (exit 1)"
          124 OK "returned no reply (exit 124)"
          124 "ERR wrong number of arguments" "returned no reply (exit 124)"
          0 -INPROG "failover already in progress"
        End
        It "stops on the selected Sentinel without fallback for '$2' (exit $1)"
          first_rc=$1
          first_reply=$2
          When call execute_sentinel_failover vk s0
          The status should eq 2
          The stderr should include "$3"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End

        It "stops after the coordinated command for '$2' (exit $1) without a target"
          first_rc=$1
          first_reply=$2
          When call execute_sentinel_failover vk
          The status should eq 2
          The stderr should include "$3"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk COORDINATED'
        End

        It "stops after the legacy command on the same Sentinel for '$2' (exit $1)"
          version=8.1.8
          legacy_rc=$1
          legacy_reply=$2
          When call execute_sentinel_failover vk
          The status should eq 2
          The stderr should include "$3"
          The stderr should not include "mode=legacy"
          The contents of file "$CLI_LOG" should eq $'s0 --raw INFO server\ns0 SENTINEL FAILOVER vk'
        End
      End
    End
  End

  # ══ data-plane verification ═════════════════════════════════════════════
  reset_clock() {
    unset SECONDS
    SECONDS=0
  }

  Describe "check_switchover_result()"
    Before "reset_clock"
    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }

    It "succeeds once the requested candidate reports master"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=slave,valkey-2.h=master"
      When call check_switchover_result "valkey-2.h" "valkey-0.h"
      The status should be success
      The stdout should include "Switchover successful: valkey-2.h is now the primary."
    End

    Context "when the new primary is already master"
      Parameters:value valkey-2.h ""
      It "waits for the old primary to report slave with expected FQDN '$1'"
        VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-2.h
        valkey_role() {
          if [ "$1" = valkey-0.h ] && (( SECONDS >= 5 )); then echo slave; else echo master; fi
        }
        When call check_switchover_result "$1" valkey-0.h
        The status should be success
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stdout should include "Switchover successful"
        The variable SECONDS should eq 5
      End

      It "times out if the old primary is unreachable with expected FQDN '$1'"
        VALKEY_POD_FQDN_LIST=valkey-2.h
        valkey_role() {
          [ "$1" = valkey-2.h ] || return 1
          echo master
        }
        When call check_switchover_result "$1" valkey-0.h
        The status should eq 1
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stdout should not include "Switchover successful"
        The stderr should include "after 300s"
        The variable SECONDS should eq 300
      End
    End

    It "limits the last role probes and sleep to the remaining verification budget"
      ut_mode=false
      VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-2.h
      timeout() {
        echo "$1 $5" >> "$CLI_LOG"
        if [ "$5" = valkey-2.h ]; then echo role:master; else echo role:unknown; fi
      }
      sleep_when_ut_mode_false() {
        if (( SECONDS == 0 )); then SECONDS=298; else SECONDS=$((SECONDS + $1)); fi
      }
      When call check_switchover_result "" valkey-0.h
      The status should eq 1
      The stdout should include "Waiting for old primary valkey-0.h to step down"
      The stderr should include "no new primary after 300s"
      The contents of file "$CLI_LOG" should eq $'5 valkey-2.h\n5 valkey-0.h\n2 valkey-2.h\n2 valkey-0.h'
      The variable SECONDS should eq 300
    End

    It "succeeds for any new primary when no candidate was requested"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=master,valkey-2.h=slave"
      When call check_switchover_result "" "valkey-0.h"
      The status should be success
      The stdout should include "Switchover successful: new primary is valkey-1.h."
    End

    It "succeeds when the only new primary is last in the list"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=slave,valkey-2.h=master"
      When call check_switchover_result "" "valkey-0.h"
      The status should be success
      The stdout should include "Switchover successful: new primary is valkey-2.h."
    End

    It "fails immediately on multiple new primaries when no candidate was requested"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=master,valkey-2.h=master"
      When call check_switchover_result "" "valkey-0.h"
      The status should eq 1
      The stdout should not include "Switchover successful"
      The stderr should include "ERROR: multiple primaries detected: valkey-1.h and valkey-2.h"
      The variable SECONDS should eq 0
    End

    It "verifies a fresh candidate even when the old list omits it"
      VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-1.h
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=slave,valkey-2.h=master"
      When call check_switchover_result "valkey-2.h" "valkey-0.h"
      The status should be success
      The stdout should include "valkey-2.h is now the primary."
    End

    It "keeps waiting and fails when a different replica was promoted"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=master,valkey-2.h=slave"
      When call check_switchover_result "valkey-2.h" "valkey-0.h"
      The status should be failure
      The stdout should include "Waiting for valkey-2.h to be promoted"
      The stderr should include "valkey-2.h is not the primary after 300s"
      The variable SECONDS should eq 300
    End
  End

  # ══ switchover flows ════════════════════════════════════════════════════
  Describe "switchover_with_candidate()"
    Context "when the candidate is already master"
      Before "reset_clock"
      valkey_role() {
        if [ "$1" = valkey-0.h ] && (( SECONDS >= 5 )); then echo slave; else echo master; fi
      }
      sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
      capture_replica_priorities() { echo capture >> "$CLI_LOG"; }
      set_replica_priority() { echo bias >> "$CLI_LOG"; }
      restore_replica_priorities() { echo restore >> "$CLI_LOG"; }
      execute_sentinel_failover() { echo failover >> "$CLI_LOG"; }

      It "waits for demotion without another failover or priority changes"
        VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-2.h
        When call switchover_with_candidate valkey-2.h
        The status should be success
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stdout should include "already the primary"
        The stdout should include "idempotent"
        The variable SECONDS should eq 5
        The contents of file "$CLI_LOG" should eq ""
      End

      It "times out if the old primary stays master"
        VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-2.h
        valkey_role() { echo master; }
        When call switchover_with_candidate valkey-2.h
        The status should eq 1
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stdout should not include "idempotent"
        The stderr should include "after 300s"
        The variable SECONDS should eq 300
        The contents of file "$CLI_LOG" should eq ""
      End

      Context "without a distinct old primary"
        Parameters:value "" valkey-2.other.svc
        It "succeeds immediately for an empty current FQDN or the same pod ('$1')"
          KB_SWITCHOVER_CURRENT_FQDN=$1
          check_switchover_result() { echo verify >> "$CLI_LOG"; }
          When call switchover_with_candidate valkey-2.h
          The status should be success
          The stdout should include "idempotent"
          The contents of file "$CLI_LOG" should eq ""
        End
      End

      It "propagates the verification failure unchanged"
        check_switchover_result() { echo "verify $*" >> "$CLI_LOG"; return 17; }
        When call switchover_with_candidate valkey-2.h
        The status should eq 17
        The stdout should not include "idempotent"
        The contents of file "$CLI_LOG" should eq "verify valkey-2.h valkey-0.h 0"
      End
    End

    It "is an idempotent success when the candidate is already master"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=slave,valkey-2.h=master"
      When call run_and_show_calls switchover_with_candidate "valkey-2.h"
      The status should be success
      The stdout should include "already the primary"
      The stdout should not include "INFO server"
      The stdout should not include "CONFIG"
      The stdout should not include "SENTINEL"
    End

    It "counts slow old-primary probes toward the 300s deadline and restores only after timeout"
      unset SECONDS
      SECONDS=7
      VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-2.h
      MOCK_PRIORITY_OVERRIDES="valkey-0.h=42,valkey-2.h=25"
      promoted=false
      wait_and_execute_targeted_failover() { promoted=true; }
      valkey_role() {
        if [ "$promoted" = false ]; then
          if [ "$1" = valkey-0.h ]; then echo master; else echo slave; fi
          return
        fi
        if [ "$1" = valkey-2.h ]; then echo master; return; fi
        echo "probe $1" >> "$CLI_LOG"
        return 1
      }
      sleep_when_ut_mode_false() {
        # Charge the 5s spent in each valkey_role subshell to the caller's clock.
        SECONDS=$((SECONDS + 5 + $1))
      }
      set_replica_priority() { echo "$SECONDS set $*" >> "$CLI_LOG"; }
      When call switchover_with_candidate valkey-2.h
      The status should eq 1
      The stdout should include "Waiting for old primary valkey-0.h to step down"
      The stderr should include "after 300s"
      The variable SECONDS should eq 307
      The value "$(grep -c '^probe valkey-0.h$' "$CLI_LOG")" should eq 30
      The contents of file "$CLI_LOG" should end with $'probe valkey-0.h\n307 set valkey-0.h 42\n307 set valkey-2.h 25'
    End

    It "fails closed when the candidate role cannot be determined"
      MOCK_ROLE=""
      When call switchover_with_candidate "valkey-2.h"
      The status should be failure
      The stderr should include "could not determine the role of valkey-2.h"
    End

    It "aborts when the candidate reports an unexpected role"
      MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-2.h=connecting"
      When call switchover_with_candidate "valkey-2.h"
      The status should be failure
      The stderr should include "expected 'slave'"
    End

    It "restores the priorities and fails when the bias cannot be applied"
      MOCK_CONFIG_SET_FAIL=1
      MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-2.h=slave"
      sleep() { :; }
      When call run_and_show_calls switchover_with_candidate "valkey-2.h"
      The status should be failure
      The stdout should include "Restoring replica-priorities"
      The stdout should not include "SENTINEL FAILOVER"
      The stderr should include "failed to apply the replica-priority bias"
    End
  End

  Describe "switchover_without_candidate()"
    Before "reset_clock"
    sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }

    It "confirms the new primary without a Sentinel probe or FAILOVER when the old primary is a replica"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=master"
      When call switchover_without_candidate
      The status should be success
      The stdout should include "Old primary valkey-0.h already stepped down; verifying without dispatch"
      The stdout should include "Switchover successful: new primary is valkey-1.h."
      The contents of file "$CLI_LOG" should not include "INFO server"
      The contents of file "$CLI_LOG" should not include "FAILOVER"
    End

    It "fails immediately on multiple new primaries without dispatch when the old primary is a replica"
      MOCK_ROLE_OVERRIDES="valkey-0.h=slave,valkey-1.h=master,valkey-2.h=master"
      When call switchover_without_candidate
      The status should eq 1
      The stdout should include "Old primary valkey-0.h already stepped down; verifying without dispatch"
      The stdout should not include "Switchover successful"
      The stderr should include "ERROR: multiple primaries detected: valkey-1.h and valkey-2.h"
      The variable SECONDS should eq 0
      The contents of file "$CLI_LOG" should not include "INFO server"
      The contents of file "$CLI_LOG" should not include "FAILOVER"
    End

    It "waits 300s without a Sentinel probe or FAILOVER when the old primary stepped down but no master appears"
      VALKEY_POD_FQDN_LIST=valkey-0.h,valkey-1.h
      valkey_role() { echo "role $1" >> "$CLI_LOG"; echo slave; }
      When call switchover_without_candidate
      The status should eq 1
      The stdout should include "already stepped down; verifying without dispatch"
      The stderr should include "no new primary after 300s"
      The variable SECONDS should eq 300
      The value "$(grep -c '^role valkey-1.h$' "$CLI_LOG")" should eq 60
      The contents of file "$CLI_LOG" should not include "INFO server"
      The contents of file "$CLI_LOG" should not include "FAILOVER"
    End

    It "propagates verification failure unchanged after the old primary steps down"
      MOCK_ROLE=slave
      check_switchover_result() { echo "verify $#:$1:$2"; return 17; }
      When call switchover_without_candidate
      The status should eq 17
      The stdout should include "verify 2::valkey-0.h"
      The contents of file "$CLI_LOG" should not include "INFO server"
      The contents of file "$CLI_LOG" should not include "FAILOVER"
    End

    Context "when the primary has already moved"
      valkey_role() {
        case "$1" in
          valkey-0.h)
            if (( SECONDS >= 5 )) && [ "${recover:-}" = yes ]; then
              echo slave
            else
              return "${probe_rc:-1}"
            fi
            ;;
          valkey-1.h) echo master ;;
          *) echo slave ;;
        esac
      }

      It "times out without dispatch if the old primary remains unreachable"
        When call switchover_without_candidate
        The status should eq 1
        The stdout should include "Primary already moved from valkey-0.h to valkey-1.h; verifying without dispatch"
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stderr should include "no new primary after 300s"
        The variable SECONDS should eq 300
        The contents of file "$CLI_LOG" should not include "INFO server"
        The contents of file "$CLI_LOG" should not include "FAILOVER"
      End

      It "verifies against the original primary and propagates the result unchanged"
        check_switchover_result() { echo "verify $#:$1:$2"; return 17; }
        When call switchover_without_candidate
        The status should eq 17
        The stdout should include "Primary already moved from valkey-0.h to valkey-1.h; verifying without dispatch"
        The stdout should include "verify 2::valkey-0.h"
        The contents of file "$CLI_LOG" should not include "INFO server"
        The contents of file "$CLI_LOG" should not include "FAILOVER"
      End

      Parameters:value 0 1
      It "waits for the old primary to report slave after an empty probe (exit $1)"
        probe_rc=$1
        recover=yes
        When call switchover_without_candidate
        The status should be success
        The stdout should include "Primary already moved from valkey-0.h to valkey-1.h; verifying without dispatch"
        The stdout should include "Waiting for old primary valkey-0.h to step down"
        The stdout should include "Switchover successful: new primary is valkey-1.h."
        The variable SECONDS should eq 5
        The contents of file "$CLI_LOG" should not include "INFO server"
        The contents of file "$CLI_LOG" should not include "FAILOVER"
      End
    End

    It "rejects multiple primaries before dispatch"
      MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-1.h=master,valkey-2.h=slave"
      When call switchover_without_candidate
      The status should eq 1
      The stderr should include "multiple primaries detected"
      The contents of file "$CLI_LOG" should not include "INFO server"
      The contents of file "$CLI_LOG" should not include "FAILOVER"
    End

    It "fails when the kernel status is unhealthy"
      KB_SWITCHOVER_CURRENT_FQDN=""
      MOCK_ROLE="slave"
      When call switchover_without_candidate
      The status should be failure
      The stderr should include "no primary found"
    End

    Context "when roles change during untargeted selection"
      setup_role_change() {
        MOCK_ROLE_OVERRIDES="valkey-0.h=master,valkey-1.h=slave,valkey-2.h=slave"
        MOCK_PRIORITY_OVERRIDES="valkey-0.h=42,valkey-1.h=25,valkey-2.h=37"
        split="valkey-0.h=slave,valkey-1.h=master,valkey-2.h=master"
        moved="valkey-0.h=slave,valkey-1.h=slave,valkey-2.h=master"
      }
      Before "setup_role_change"

      precheck_untargeted_candidate() {
        MOCK_ROLE_OVERRIDES=${after_precheck:-$MOCK_ROLE_OVERRIDES}
      }
      wait_and_execute_targeted_failover() {
        echo "dispatch $1" >> "$CLI_LOG"
        MOCK_ROLE_OVERRIDES=${after_dispatch:-$split}
      }

      Context "with split brain after dispatch"
        Parameters:value 1 2
        It "rejects two new primaries immediately after dispatch to valkey-$1 and restores priorities"
          if [ "$1" = 2 ]; then
            MOCK_PRIORITY_OVERRIDES="valkey-0.h=42,valkey-1.h=0,valkey-2.h=37"
          fi
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "multiple primaries detected: valkey-1.h and valkey-2.h"
          The stdout should not include "Switchover successful"
          The variable SECONDS should eq 0
          The contents of file "$CLI_LOG" should include "dispatch valkey-$1.h"
          The contents of file "$CLI_LOG" should include "valkey-0.h -p 6379 CONFIG SET replica-priority 42"
          if [ "$1" = 1 ]; then
            The contents of file "$CLI_LOG" should include "valkey-1.h -p 6379 CONFIG SET replica-priority 25"
          fi
          The contents of file "$CLI_LOG" should end with "valkey-2.h -p 6379 CONFIG SET replica-priority 37"
        End
      End

      It "accepts the sole new primary immediately even if another candidate was selected"
        after_dispatch=$moved
        When call switchover_without_candidate
        The status should be success
        The contents of file "$CLI_LOG" should include "dispatch valkey-1.h"
        The stdout should include "Switchover successful: new primary is valkey-2.h."
        The variable SECONDS should eq 0
      End

      It "rejects a concurrently promoted candidate with another primary before any write"
        after_precheck=$split
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "multiple primaries detected: valkey-1.h and valkey-2.h"
        The stdout should not include "idempotent"
        The contents of file "$CLI_LOG" should not include "CONFIG SET"
        The contents of file "$CLI_LOG" should not include "dispatch"
      End

      It "verifies the original primary stepped down when another replica won during precheck"
        after_precheck=$moved
        When call switchover_without_candidate
        The status should be success
        The stdout should include "Primary already moved from valkey-0.h to valkey-2.h"
        The stdout should include "Switchover successful: new primary is valkey-2.h"
        The contents of file "$CLI_LOG" should end with "valkey-0.h -p 6379 --raw INFO replication"
        The contents of file "$CLI_LOG" should not include "CONFIG SET"
        The contents of file "$CLI_LOG" should not include "dispatch"
      End

      It "rejects two other replicas promoted during precheck without writing or dispatching"
        VALKEY_POD_FQDN_LIST+=,valkey-3.h
        MOCK_ROLE_OVERRIDES+=,valkey-3.h=slave
        after_precheck="$moved,valkey-3.h=master"
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "multiple primaries detected: valkey-2.h and valkey-3.h"
        The contents of file "$CLI_LOG" should not include "CONFIG SET"
        The contents of file "$CLI_LOG" should not include "dispatch"
      End
    End

    replica() {
      printf 'name\n%s:6379\nrunid\n%s\nslave-priority\n%s\nflags\n%s\n' "$1" "$2" "$3" "${4:-slave}"
      printf 'master-link-status\nok\ninfo-refresh\n42\nlast-ping-reply\n3\nlast-ok-ping-reply\n4\n'
    }

    Context "when failover starts after biasing the selected replica"
      It "confirms a different new primary and the old primary's demotion without waiting or dispatching"
        unset SECONDS VALKEY_CLI_TLS_ARGS SENTINEL_PASSWORD
        SECONDS=0
        VALKEY_COMPONENT_NAME=vk
        SENTINEL_POD_FQDN_LIST=s0
        VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-10.svc
        KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
        live_primary=vk-0.svc
        calls="$SHELLSPEC_TMPBASE/failover-calls"
        : > "$calls"

        monotonic_cs() { echo 100; }
        sleep_when_ut_mode_false() { SECONDS=$((SECONDS + $1)); }
        valkey_role() {
          if [ "$live_primary" = vk-10.svc ]; then echo "role $1" >> "$calls"; fi
          if [ "$1" = "$live_primary" ]; then echo master; else echo slave; fi
        }
        get_run_id() {
          case "$1" in
            vk-0.svc) echo feed ;;
            vk-1.svc) echo cafe ;;
            vk-10.svc) echo beef ;;
          esac
        }
        get_replica_priority() {
          case "$1" in
            vk-0.svc) echo 42 ;;
            vk-1.svc) echo 25 ;;
            vk-10.svc) echo 37 ;;
          esac
        }
        set_replica_priority() {
          echo "SET $1 $2" >> "$calls"
          if [ "$1 $2" = "vk-10.svc 100" ]; then live_primary=vk-10.svc; fi
        }
        valkey-cli() {
          shift 5
          echo "$*" >> "$calls"
          case "$*" in
            "--raw INFO server") sentinel_info 9.2.2 ;;
            "--raw SENTINEL MASTER vk")
              if [ "$live_primary" = vk-10.svc ]; then printf 'flags\nmaster,failover_in_progress\n'
              else printf 'flags\nmaster\nrunid\nfeed\nnum-slaves\n2\n'; fi ;;
            "--raw SENTINEL REPLICAS vk")
              replica vk-1.svc cafe 25
              replica vk-10.svc beef 37 ;;
          esac
        }
        When call switchover_without_candidate
        The status should be success
        The variable SECONDS should eq 0
        The stdout should include "Switchover successful: new primary is vk-10.svc."
        The stderr should include "failover already in progress on s0"
        The contents of file "$calls" should include $'SET vk-0.svc 100\nSET vk-1.svc 1\nSET vk-10.svc 100'
        The contents of file "$calls" should not include "FAILOVER"
        The contents of file "$calls" should end with $'role vk-10.svc\nrole vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End
    End

    Context "when selecting a replica from Sentinel snapshots"
      setup_selection() {
        VALKEY_COMPONENT_NAME=vk
        SENTINEL_POD_FQDN_LIST=s0
        VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc,vk-10.svc
        KB_SWITCHOVER_CURRENT_FQDN=vk-0.svc
        calls="${SHELLSPEC_TMPBASE}/selection-calls"
        : > "$calls"
        p1=25 p10=37
        scenario=""
        verify_rc=0
      }
      Before "setup_selection"

      monotonic_cs() { echo 100; }
      sleep_when_ut_mode_false() {
        echo "sleep $1" >> "$calls"
        SECONDS=$((SECONDS + $1))
      }
      valkey_role() {
        case "$1" in
          vk-0.svc) echo master ;;
          vk-1.svc)
            if [ "$scenario" = promoted ] && grep -q REPLICAS "$calls"; then echo master
            else echo slave; fi ;;
          vk-10.svc)
            [ "$scenario" != scaled-in ] || return 1
            echo slave ;;
          *) return 1 ;;
        esac
      }
      get_run_id() {
        case "$1" in
          vk-0.svc)
            if [ "$scenario" = changed-master ]; then echo "run_id $1 $2" >> "$calls"; fi
            echo feed ;;
          vk-1.svc)
            if [ "$scenario" != restarted ]; then echo cafe
            elif grep -q REPLICAS "$calls"; then echo dd
            else echo aa; fi ;;
          vk-10.svc)
            if [ "$scenario" = runid-error ] && [ "$SECONDS" -eq 0 ]; then return 1; fi
            echo beef ;;
          *) return 1 ;;
        esac
      }
      get_replica_priority() {
        case "$1" in
          vk-0.svc) echo 42 ;;
          vk-1.svc)
            if [ "$scenario" = zero-race ] && grep -q REPLICAS "$calls"; then echo 0
            else echo "$p1"; fi ;;
          vk-10.svc)
            if [ "$SECONDS" -eq 0 ]; then
              case "$scenario" in
                read-error) return 1 ;;
                invalid) echo 3x; return ;;
              esac
            fi
            echo "$p10" ;;
          *) return 1 ;;
        esac
      }
      set_replica_priority() {
        echo "SET $1 $2" >> "$calls"
        if [ "$scenario" = restore-error ] && [ "$1 $2" = "vk-1.svc 25" ]; then return 1; fi
        case "$1" in
          vk-1.svc) p1=$2 ;;
          vk-10.svc) p10=$2 ;;
        esac
        if [ "$scenario" = late ] && [ "$p1" = 1 ]; then SECONDS=11; fi
        return 0
      }
      check_switchover_result() {
        echo "verify $1 $2" >> "$calls"
        return "$verify_rc"
      }

      valkey-cli() {
        local host=$3 extra="" id=cafe master_id=feed count=2
        shift 5
        case "$scenario" in
          duplicate|scaled-in|runid-error|read-error|invalid|transient|persistent) extra=cafe ;;
          mixed) if [ "$host" = s1 ]; then extra=cafe; fi ;;
          late|restore-error) if [ "$p1" = 1 ]; then extra=cafe; fi ;;
          restarted)
            id=$(get_run_id vk-1.svc)
            if [ "$id" = dd ]; then extra=dd; fi ;;
        esac
        echo "$host $*" >> "$calls"
        case "$*" in
          "--raw INFO server")
            if [ "$scenario" = legacy ]; then
              sentinel_info 8.1.8
            else
              sentinel_info 9.2.2
            fi ;;
          "--raw SENTINEL MASTER vk")
            if [ "$scenario" = switching ]; then printf 'flags\nmaster,failover_in_progress\n'; return; fi
            if [ -n "$extra" ] || [ "$scenario" = ghost ]; then count=3; fi
            if [ "$scenario" = down-priority ]; then count=4; fi
            if [ "$p1" = 1 ]; then
              case "$scenario:$host" in
                changed-master:*) master_id=beef ;;
                empty-master:s0) master_id="" ;;
                disconnected-master:s0)
                  printf 'flags\ns_down,master,disconnected\nrunid\nbeef\nnum-slaves\n2\n'
                  return ;;
                demoted-master:s0)
                  printf 'flags\nmaster\nrole-reported\nslave\nrunid\nbeef\nnum-slaves\n2\n'
                  return ;;
                demoted-master:s1)
                  printf 'flags\nmaster\nrole-reported\nmaster\nrunid\nfeed\nnum-slaves\n2\n'
                  return ;;
              esac
            fi
            printf 'flags\nmaster\nrunid\n%s\nnum-slaves\n%s\n' "$master_id" "$count" ;;
          "--raw SENTINEL REPLICAS vk")
            if [ "$scenario" = down-priority ]; then
              replica vk-8.svc "" 1 s_down,slave,disconnected
              replica vk-9.svc dead 1 s_down,o_down,slave,disconnected
            fi
            if [ "$scenario" = ghost ]; then
              replica vk-1.svc dead 25 s_down,slave,disconnected
              replica vk-3.svc cafe "$p1"
            elif [ "$scenario" = all-alias ]; then
              replica vk-3.svc cafe "$p1"
              replica vk-4.svc beef "$p10"
              return
            else
              replica vk-1.svc "$id" "$p1"
            fi
            if [ -n "$extra" ]; then replica vk-3.svc "$extra" "$p1"; fi
            if [ "$scenario" = persistent ] || { [ "$scenario" = transient ] && [ "$SECONDS" -eq 0 ]; }; then
              replica vk-10.svc beef "$p10" s_down,slave
            else
              replica vk-10.svc beef "$p10"
            fi ;;
          "SENTINEL FAILOVER vk COORDINATED")
            case "$scenario" in
              unknown) return 124 ;;
              rejected) echo "ERR rejected" ;;
              *) echo OK ;;
            esac ;;
          "SENTINEL FAILOVER vk") echo OK ;;
          *) return 1 ;;
        esac
      }

      It "prechecks the first replica, biases, dispatches, verifies and restores in order"
        p10=1
        When call switchover_without_candidate
        The status should be success
        The stdout should include "mode=coordinated"
        The contents of file "$calls" should eq $'s0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\nSET vk-0.svc 100\nSET vk-1.svc 1\nSET vk-10.svc 100\ns0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk COORDINATED\nverify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 1'
      End

      It "skips dispatch and the post-bias replica query when Sentinel reports a different primary runid"
        scenario=changed-master
        When call switchover_without_candidate
        The status should be success
        The stdout should include "Biasing"
        The stderr should include "failover already in progress on s0"
        The contents of file "$calls" should eq $'s0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\nrun_id vk-0.svc 1\nSET vk-0.svc 100\nSET vk-1.svc 1\nSET vk-10.svc 100\ns0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\nverify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      Context "with an unusable Sentinel master identity"
        Parameters:value empty missing invalid
        It "returns retry status 1 when runid is $1"
          raw=$'flags\nmaster\n'
          case "$1" in
            empty) raw+=$'runid\n\n' ;;
            invalid) raw+=$'runid\nzz\n' ;;
          esac
          raw+=$'num-slaves\n2'
          When call parse_sentinel_master_meta "$raw" feed
          The status should eq 1
          The stdout should eq ""
        End
      End

      It "continues past an empty master runid and dispatches once through the next Sentinel"
        scenario=empty-master
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_without_candidate
        The status should be success
        The stdout should include "accepted by s1"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should include $'s0 --raw SENTINEL MASTER vk\ns1 --raw INFO server\ns1 --raw SENTINEL MASTER vk\ns1 --raw SENTINEL REPLICAS vk\ns1 SENTINEL FAILOVER vk COORDINATED'
        The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      It "skips a disconnected Sentinel with a stale master runid and dispatches once through the next Sentinel"
        scenario=disconnected-master
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_without_candidate
        The status should be success
        The stdout should include "accepted by s1"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should include $'s0 --raw SENTINEL MASTER vk\ns1 --raw INFO server\ns1 --raw SENTINEL MASTER vk\ns1 --raw SENTINEL REPLICAS vk\ns1 SENTINEL FAILOVER vk COORDINATED'
        The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      It "skips a Sentinel that reports the old master as a replica and dispatches once through the next Sentinel"
        scenario=demoted-master
        SENTINEL_POD_FQDN_LIST=s0,s1
        When call switchover_without_candidate
        The status should be success
        The stdout should include "accepted by s1"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should include $'s0 --raw SENTINEL MASTER vk\ns1 --raw INFO server\ns1 --raw SENTINEL MASTER vk\ns1 --raw SENTINEL REPLICAS vk\ns1 SENTINEL FAILOVER vk COORDINATED'
        The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      It "ignores priority 1 on down non-candidates with empty or stale runids"
        scenario=down-priority
        When call switchover_without_candidate
        The status should be success
        The stdout should include "accepted by s0"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      Context "with an unsafe first replica"
        Parameters:value duplicate ghost mixed
        It "skips vk-1 without a single write or retry and promotes vk-10 ($1)"
          scenario=$1
          if [ "$1" = mixed ]; then SENTINEL_POD_FQDN_LIST=s0,,s1; fi
          When call switchover_without_candidate
          The status should be success
          The stdout should include "mode=coordinated"
          if [ "$1" = ghost ]; then
            The stderr should include "ghost_alias"
          else
            The stderr should include "multiple replicas"
          fi
          The contents of file "$calls" should not include "SET vk-1.svc"
          The contents of file "$calls" should not include "sleep"
          The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-10.svc 37'
        End
      End

      Context "with a skipped priority-1 alias"
        Parameters:value 0 1
        It "restores priority 1 after verification returns $1"
          scenario=duplicate
          verify_rc=$1
          p1=1
          When call switchover_without_candidate
          The status should eq "$verify_rc"
          The stdout should include "mode=coordinated"
          The stderr should include "multiple replicas"
          The contents of file "$calls" should include $'SET vk-1.svc 100\nSET vk-10.svc 1'
          The contents of file "$calls" should end with $'s0 SENTINEL FAILOVER vk COORDINATED\nverify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 1\nSET vk-10.svc 37'
        End
      End

      It "allows a full five seconds per probe and completes the round after ten seconds"
        SENTINEL_POD_FQDN_LIST=dead,s1
        target_deadline=2
        timeout() { echo "timeout $1" >> "$calls"; return 124; }
        check_sentinel_priority_ready() {
          if [ "$3" = 1 ]; then [ "$1" = s1 ]; return; fi
          if [ "$1" = dead ]; then
            ut_mode=false
            run_with_timeout probe || :
            ut_mode=true
            SECONDS=$((SECONDS + 5))
            return 1
          fi
          if [ "$4" = vk-1.svc ]; then return 3; fi
          return 0
        }
        When call switchover_without_candidate
        The status should be success
        The stdout should include "accepted by s1"
        The stderr should include "vk-1.svc"
        The variable SECONDS should eq 10
        The value "$(grep -c '^timeout 5$' "$calls")" should eq 2
        The contents of file "$calls" should include "verify  vk-0.svc"
      End

      Context "without an eligible replica"
        Parameters:value all-alias all-zero
        It "fails closed without retries, writes or dispatch ($1)"
          scenario=$1
          if [ "$1" = all-zero ]; then p1=0 p10=0; fi
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "no eligible replica"
          The contents of file "$calls" should not include "sleep"
          The contents of file "$calls" should not include "SET"
          The contents of file "$calls" should not include "FAILOVER"
        End
      End

      It "fails closed immediately when the only live replica is aliased and the other pod was scaled in"
        scenario=scaled-in
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "multiple replicas"
        The stderr should include "no eligible replica"
        The variable SECONDS should eq 0
        The contents of file "$calls" should not include "sleep"
        The contents of file "$calls" should not include "SET"
        The contents of file "$calls" should not include "FAILOVER"
      End

      Context "when priority is zero"
        Parameters:value zero zero-race
        It "protects never-promote even if it changes before capture ($1)"
          scenario=$1
          if [ "$1" = zero ]; then p1=0; fi
          When call switchover_without_candidate
          The status should be success
          The stdout should include "mode=coordinated"
          The stderr should include "replica-priority=0"
          The contents of file "$calls" should not include "SET vk-1.svc"
          The value "$(grep -c 'SET vk-0.svc 100' "$calls")" should eq 1
          The contents of file "$calls" should include "verify  vk-0.svc"
        End
      End

      It "restores immediately on a duplicate after bias and still tries the next replica"
        scenario=late
        When call switchover_without_candidate
        The status should be success
        The stdout should include "mode=coordinated"
        The stderr should include "multiple replicas"
        The variable SECONDS should eq 11
        The contents of file "$calls" should include $'SET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37\ns0 --raw SENTINEL MASTER vk'
        The contents of file "$calls" should include "verify  vk-0.svc"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End

      It "stops after a late alias if restoration fails and still restores the remaining peer"
        scenario=restore-error
        When call switchover_without_candidate
        The status should eq 1
        The stdout should include "Biasing"
        The stderr should include "multiple replicas"
        The stderr should include "failed to restore replica-priority on vk-1.svc"
        The variable p1 should eq 1
        The value "${_orig_prio_values[*]}" should eq "42 25 37"
        The contents of file "$calls" should end with $'SET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
        The contents of file "$calls" should not include $'SET vk-10.svc 1\n'
        The contents of file "$calls" should not include "FAILOVER"
      End

      It "skips a restarted replica without biasing its new aliased run_id"
        scenario=restarted
        When call switchover_without_candidate
        The status should be success
        The stdout should include "mode=coordinated"
        The stderr should include "run_id changed since precheck (aa -> dd)"
        The contents of file "$calls" should not include "SET vk-1.svc"
        The contents of file "$calls" should include $'SET vk-10.svc 1\n'
        The contents of file "$calls" should end with $'s0 SENTINEL FAILOVER vk COORDINATED\nverify  vk-0.svc\nSET vk-0.svc 42\nSET vk-10.svc 37'
      End

      Context "when failover is already in progress"
        Parameters:value 0 1
        It "verifies any new master and returns $1"
          scenario=switching
          verify_rc=$1
          When call switchover_without_candidate
          The status should eq "$verify_rc"
          The contents of file "$calls" should eq $'s0 --raw SENTINEL MASTER vk\nverify  vk-0.svc'
        End
      End

      Context "when the replica becomes master after precheck"
        Parameters:value 0 1
        It "verifies demotion of the discovered old master once and returns $1"
          scenario=promoted
          verify_rc=$1
          unset KB_SWITCHOVER_CURRENT_FQDN
          When call switchover_without_candidate
          The status should eq "$verify_rc"
          if [ "$1" = 0 ]; then
            The stdout should include "already the primary"
          fi
          The contents of file "$calls" should eq $'s0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\nverify vk-1.svc vk-0.svc'
        End
      End

      Context "when a second replica recovers"
        Parameters:value transient runid-error read-error invalid
        It "retries only the transient replica ($1)"
          scenario=$1
          When call switchover_without_candidate
          The status should be success
          The stdout should include "mode=coordinated"
          The stderr should include "multiple replicas"
          The variable SECONDS should eq 1
          The value "$(grep -c REPLICAS "$calls")" should eq "$([ "$1" = transient ] && echo 4 || echo 3)"
          The contents of file "$calls" should include "verify  vk-0.svc"
        End
      End

      It "stops retrying unhealthy views after the ten-second window"
        scenario=persistent
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "no eligible replica"
        The variable SECONDS should eq 10
        The contents of file "$calls" should not include "SET"
        The contents of file "$calls" should not include "FAILOVER"
      End

      It "uses the discovered master for capture and verification on 8.x"
        unset KB_SWITCHOVER_CURRENT_FQDN
        VALKEY_POD_FQDN_LIST=vk-1.svc,vk-0.svc,vk-10.svc
        scenario=legacy
        When call switchover_without_candidate
        The status should be success
        The stdout should include "mode=legacy"
        The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should not include "COORDINATED"
        The contents of file "$calls" should include $'s0 SENTINEL FAILOVER vk\nverify  vk-0.svc'
      End

      It "restores and aborts when dispatch is rejected throughout the targeted budget"
        scenario=rejected
        When call switchover_without_candidate
        The status should eq 1
        The stdout should include "Biasing"
        The stderr should include "within 30s"
        The variable SECONDS should eq 30
        The contents of file "$calls" should not include "verify"
        The contents of file "$calls" should end with $'SET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
      End

      Context "after dispatch"
        Parameters
          unknown 0
          unknown 1
          accepted 1
        End
        It "verifies any new primary and restores ($1, verification status $2)"
          scenario=$1
          verify_rc=$2
          When call switchover_without_candidate
          The status should eq "$verify_rc"
          The stdout should include "Biasing"
          if [ "$1" = unknown ]; then
            The stderr should include "outcome unknown"
          fi
          The value "$(grep -c FAILOVER "$calls")" should eq 1
          The contents of file "$calls" should end with $'verify  vk-0.svc\nSET vk-0.svc 42\nSET vk-1.svc 25\nSET vk-10.svc 37'
        End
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
      candidate_original=25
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
        "vk-0.svc info replication"|"vk-0.svc --raw INFO replication") echo "role:master" ;;
        "vk-10.svc info replication"|"vk-10.svc --raw INFO replication")
          [ "$scenario" != deleted ] || return 1
          echo "role:slave"
          ;;
        "vk-1.svc info replication"|"vk-1.svc --raw INFO replication") echo "role:slave" ;;
        "vk-1.svc --raw INFO server")
          case "$scenario" in
            slow-first|slow-always|at-limit)
              if grep -q REPLICAS "$calls"; then advance_clock 80; fi ;;
            invalid-id) echo 'run_id:not-hex'; return ;;
            duplicate-run-id) printf 'run_id:cafe\nrun_id:cafe\n'; return ;;
            empty-run-id) echo 'run_id:'; return ;;
            numeric-id) echo 'run_id:0000000000000000000000000000000000000001'; return ;;
            failed-id) echo 'run_id:cafe'; return 124 ;;
            protocol-error) printf 'NOAUTH Authentication required.\nrun_id:cafe\n'; return ;;
            retry-id) if [ "$(grep -c '^vk-1.svc --raw INFO server$' "$calls")" -lt 3 ]; then return 124; fi ;;
            retry-before-send)
              if grep -q REPLICAS "$calls"; then return 124; fi ;;
            restarted) echo 'run_id:beef'; return ;;
            restart-before-send)
              if grep -q REPLICAS "$calls"; then echo 'run_id:beef'; return; fi ;;
          esac
          printf '# Server\r\nvalkey_version:9.2.2\r\nrun_id:cafe\r\n'
          ;;
        "vk-0.svc CONFIG GET replica-priority"|"vk-0.svc --raw CONFIG GET replica-priority")
          [ "$scenario" != missing-current ] || return 1
          printf 'replica-priority\n42\n'
          ;;
        "vk-1.svc CONFIG GET replica-priority"|"vk-1.svc --raw CONFIG GET replica-priority")
          if grep -q 'vk-1.svc CONFIG SET' "$calls"; then
            case "$scenario" in
              slow-first|slow-always) advance_clock 71 ;;
              slow-snapshot) if [ "$(grep -c REPLICAS "$calls")" -eq 1 ]; then advance_clock 71; fi ;;
              at-limit) advance_clock 70 ;;
            esac
            [ "$scenario" != changed-priority ] || { printf 'replica-priority\n9\n'; return; }
            printf 'replica-priority\r\n1\r\n'
            [ "$scenario" != live-priority-timeout ] || return 124
          else
            printf 'replica-priority\r\n%s\r\n' "$candidate_original"
            [ "$scenario" != missing-candidate ] || return 124
          fi
          ;;
        "vk-10.svc CONFIG GET replica-priority"|"vk-10.svc --raw CONFIG GET replica-priority")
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
          if [ "$scenario" = at-limit ]; then advance_clock 200; fi
          case "$host" in
            dead) return 124 ;;
            legacy) sentinel_info 8.1.8 ;;
            s0) sentinel_info "$version" ;;
            *) sentinel_info 9.2.2 ;;
          esac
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
        "legacy SENTINEL FAILOVER vk")
          echo "$host" >> "$sends"
          [ "$scenario" != legacy-timeout ] || return 124
          echo "INPROG Failover already in progress"
          ;;
        *" SENTINEL FAILOVER vk COORDINATED")
          echo "$host" >> "$sends"
          [ "$host" != reject ] || { echo "ERR failover in progress"; return; }
          [ "$host" != refuse ] || { echo "NOGOODSLAVE No suitable replica to promote"; return; }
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

    check_switchover_result() {
      echo "verify $1 $2" >> "$calls"
      if [ "$scenario" = verification-failed ]; then return 7; fi
    }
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

    It "biases and verifies a scale-out candidate before restoring the original priorities"
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-10.svc
      KB_SWITCHOVER_CURRENT_FQDN=stale.svc
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "Biasing Sentinel toward candidate vk-1.svc"
      The stdout should include "Sentinel FAILOVER accepted"
      The stdout should include "Restoring replica-priorities"
      The contents of file "$calls" should include $'vk-1.svc CONFIG SET replica-priority 1\n'
      The contents of file "$calls" should end with $'s0 SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-10.svc CONFIG SET replica-priority 37\nvk-1.svc CONFIG SET replica-priority 25'
    End

    It "restores after verification fails and returns the verification status"
      scenario=verification-failed
      When call switchover_with_candidate vk-1.svc
      The status should eq 7
      The stdout should include "Restoring replica-priorities"
      The contents of file "$calls" should end with $'s0 SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
    End

    It "restores without verifying when every confirmed Sentinel rejects the failover"
      SENTINEL_POD_FQDN_LIST=reject,refuse
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stderr should include "30s"
      The stdout should include "Restoring replica-priorities"
      The contents of file "$sends" should eq $'reject\nrefuse'
      The value "$(grep ' SENTINEL FAILOVER ' "$calls")" should eq $'reject SENTINEL FAILOVER vk COORDINATED\nrefuse SENTINEL FAILOVER vk COORDINATED'
      The contents of file "$calls" should not include "verify"
      The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
    End

    Context "snapshot age before FAILOVER"
      It "fetches a new snapshot after a slow first recheck"
        scenario=slow-first
        When call switchover_with_candidate vk-1.svc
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
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The stderr should include "snapshot from s0 is 1510ms old"
        The contents of file "$sends" should eq "ready"
      End

      It "restores priorities at the 30s deadline when every recheck is slow"
        scenario=slow-always
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "1510ms old"
        The stderr should include "30s"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should end with $'vk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End

      It "excludes a 2s version probe from the 1500ms snapshot limit"
        scenario=at-limit
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The value "$(grep -c '^s0 --raw INFO server$' "$calls")" should eq 1
        The value "$(grep -c REPLICAS "$calls")" should eq 1
        The contents of file "$sends" should eq "s0"
      End

      Parameters:value 1 2
      It "restores priorities without dispatch if clock read $1 fails"
        fail_clock_read=$1
        When call switchover_with_candidate vk-1.svc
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
          When call switchover_with_candidate vk-1.svc
          The status should be success
          The stdout should include "Sentinel FAILOVER accepted by s0 (mode=coordinated)"
          The stderr should eq ""
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk COORDINATED'
        End
      End

      Context "with a legacy or unconfirmed Sentinel version"
        Parameters:value 9.0.0 9.0.1 9.0.4 9.1.0 8.0.9 8.1.3 8.1.8 missing redis-only 9.1.0-rc1 9.0.5-rc1 9.2.2-dev dev
        It "dispatches once in legacy mode for Sentinel $1"
          version=$1
          When call switchover_with_candidate vk-1.svc
          The status should be success
          The stdout should include "Sentinel FAILOVER accepted by s0 (mode=legacy)"
          The stderr should eq "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO"
          The value "$(grep '^s0 ' "$calls")" should eq $'s0 --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk\ns0 SENTINEL FAILOVER vk'
          The contents of file "$calls" should include $'s0 SENTINEL FAILOVER vk\nverify vk-1.svc vk-0.svc'
        End
      End

      Context "with a failed Sentinel probe"
        Parameters:value timeout partial denied empty malformed duplicate
        It "skips s0 before taking a snapshot on INFO failure ($1)"
          version=$1
          SENTINEL_POD_FQDN_LIST=s0,s1
          When call switchover_with_candidate vk-1.svc
          The status should be success
          The stdout should include "FAILOVER accepted by s1 (mode=coordinated)"
          The value "$(grep '^s0 ' "$calls")" should eq "s0 --raw INFO server"
          The contents of file "$sends" should eq "s1"
        End
      End

      It "probes again after a transient failure and caches only the successful reply"
        scenario="recover-probe"
        version=timeout
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted by s0 (mode=coordinated)"
        The value "$(grep -c '^s0 --raw INFO server$' "$calls")" should eq 2
        The contents of file "$sends" should eq "s0"
      End

      It "restores priorities when all version probes fail"
        version=denied
        SENTINEL_POD_FQDN_LIST=s0,dead
        When call switchover_with_candidate vk-1.svc
        The status should eq 1
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$sends" should eq ""
        The contents of file "$calls" should not include "SENTINEL MASTER"
        The contents of file "$calls" should end with $'vk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when Sentinel advertises a non-pod address"
      Parameters:value 10.0.0.2:31111 '[2001:db8::2]:31111' abc.elb.amazonaws.com:6379 vk-1.svc:6379 vk-9Xsvc:6379
      It "accepts $1 with a matching runid"
        target="${target/10.0.0.2:31111/$1}"
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "FAILOVER accepted"
        The contents of file "$sends" should eq "s0"
      End
    End

    Context "without a candidate domain"
      Parameters:value "" vk-1
      It "uses only the runid for '$1'"
        target="${target/10.0.0.2:31111/vk-9.svc:6379}"
        When call check_sentinel_priority_ready s0 cafe 1 "$1"
        The status should be success
      End
    End

    It "returns 3 even for a disconnected alias with the only matching runid"
      target="${target/10.0.0.2:31111/vk-9.svc:6379}"
      target="${target/flags$'\n'slave/flags$'\n'slave,disconnected}"
      When call check_sentinel_priority_ready s0 cafe 0 vk-1.svc
      The status should eq 3
      The stderr should include "ghost_alias"
    End

    It "keeps an odd snapshot transient even when an earlier entry is an alias"
      override="${target/10.0.0.2:31111/vk-9.svc:6379}"$'\n'"$peer"$'\nextra'
      When call check_sentinel_priority_ready s0 cafe 0 vk-1.svc
      The status should eq 1
      The stderr should include "ghost_alias"
    End

    It "keeps the targeted wait budget when only the stale name has the new runid"
      target="${target/10.0.0.2:31111/vk-9.svc:6379}"
      When call switchover_with_candidate vk-1.svc
      The status should eq 1
      The stdout should include "Biasing"
      The stderr should include "ghost_alias"
      The stderr should include "within 30s"
      The contents of file "$sends" should eq ""
    End

    It "sends only to the ready Sentinel with an advertised address over TLS"
      SENTINEL_POD_FQDN_LIST=dead,stale,ready
      VALKEY_CLI_TLS_ARGS="--tls --cacert /tls/ca.crt"
      SENTINEL_PASSWORD="sentinelpass"
      VALKEY_DEFAULT_PASSWORD="valkeypass"
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by ready (mode=coordinated)"
      The value "$(grep ' SENTINEL FAILOVER ' "$calls")" should eq "ready SENTINEL FAILOVER vk COORDINATED"
      The contents of file "$sends" should eq "ready"
      The value "$(grep '^dead ' "$calls")" should eq "dead --raw INFO server"
      The contents of file "$calls" should include "stale --raw SENTINEL REPLICAS vk"
      The contents of file "$calls" should include $'ready --raw SENTINEL REPLICAS vk\nvk-1.svc --raw INFO server\nvk-1.svc --raw CONFIG GET replica-priority\nready SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc'
      The contents of file "$calls" should not include "sleep"
    End

    It "skips a Sentinel reporting an s_down master and sends only to the healthy Sentinel"
      SENTINEL_POD_FQDN_LIST=s-down,ready
      target="${target/19999/8500}"
      peer="${peer/42/315}"
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted by ready"
      The contents of file "$calls" should include "s-down --raw SENTINEL MASTER vk"
      The contents of file "$calls" should include "ready --raw SENTINEL REPLICAS vk"
      The contents of file "$sends" should eq "ready"
    End

    It "times out without FAILOVER and restores all priorities when no Sentinel reports healthy master flags"
      SENTINEL_POD_FQDN_LIST=s-down,o-down,disconnected,forced,missing-flags
      When call switchover_with_candidate vk-1.svc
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
      When call switchover_with_candidate vk-1.svc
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
        check_switchover_result() { echo "verify $1 $2" >> "$calls"; return "$verify_rc"; }
        When call switchover_with_candidate vk-1.svc
        The status should eq "$verify_rc"
        The stdout should include "Biasing"
        The stderr should include "outcome unknown"
        The contents of file "$sends" should eq "timeout"
        The contents of file "$calls" should end with $'timeout SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when Sentinel replies that a failover is in progress"
      Parameters:value INPROG -INPROG '(error) INPROG' '(error) -INPROG'
      It "verifies without dispatching to another Sentinel ($1)"
        SENTINEL_POD_FQDN_LIST=inprog,ready
        inprog=$1
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "Biasing"
        The stderr should include "in progress"
        The contents of file "$sends" should eq "inprog"
        The contents of file "$calls" should end with $'inprog SENTINEL FAILOVER vk COORDINATED\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when the targeted legacy outcome is unknown"
      Parameters
        legacy-timeout "outcome unknown"
        legacy-inprog "failover already in progress"
      End
      It "verifies before restoring priorities without trying the next Sentinel ($1)"
        SENTINEL_POD_FQDN_LIST=legacy,ready
        scenario=$1
        When call switchover_with_candidate vk-1.svc
        The status should be success
        The stdout should include "Biasing"
        The stderr should include "$2"
        The contents of file "$sends" should eq "legacy"
        The contents of file "$calls" should not include "ready --raw"
        The contents of file "$calls" should end with $'legacy SENTINEL FAILOVER vk\nverify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 37'
      End
    End

    Context "when the master snapshot shows a failover in progress"
      Parameters:value master,failover_in_progress s_down,master,failover_in_progress
      It "verifies without dispatching and then restores priorities ($1)"
        SENTINEL_POD_FQDN_LIST=switching,ready
        switching_flags=$1
        When call switchover_with_candidate vk-1.svc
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
        When call switchover_with_candidate vk-1.svc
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
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "accepts INFO aged 27999ms when down-after is 60000ms"
      master_reply="${master_reply/20000/60000}"
      target="${target/19999/27999}"
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "waits for a peer originally at 1 to converge and restores 1 after verification"
      peer_original=1
      peer="${peer%100}1"
      scenario=converge
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$calls" should include $'sleep 1\n'
      The contents of file "$calls" should include $'verify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 25\nvk-10.svc CONFIG SET replica-priority 1'
      The contents of file "$sends" should eq "s0"
    End

    It "never fails over with a competing 1 and restores the peer on timeout"
      peer_original=1
      peer="${peer%100}1"
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$calls" should end with "vk-10.svc CONFIG SET replica-priority 1"
      The contents of file "$sends" should eq ""
    End

    It "rejects a competing replica missing from the local pod list"
      VALKEY_POD_FQDN_LIST=vk-0.svc,vk-1.svc
      peer="${peer%100}1"
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$sends" should eq ""
    End

    It "accepts a non-competing priority other than the bias value"
      peer="${peer%100}2"
      When call switchover_with_candidate vk-1.svc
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
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$calls" should not include "vk-10.svc CONFIG SET"
    End

    It "temporarily overrides priority zero for an explicit candidate and restores zero"
      candidate_original=0
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stderr should include "candidate vk-1.svc has replica-priority=0"
      The stdout should include "FAILOVER accepted"
      The contents of file "$calls" should include $'vk-1.svc CONFIG SET replica-priority 1\n'
      The contents of file "$calls" should include $'verify vk-1.svc vk-0.svc\nvk-0.svc CONFIG SET replica-priority 42\nvk-1.svc CONFIG SET replica-priority 0'
    End

    It "rejects numerically equal but different runid strings"
      scenario=numeric-id
      target="${target/cafe/1}"
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "30s"
      The contents of file "$sends" should eq ""
    End

    Context "when the raw replies cannot establish a complete snapshot"
      Parameters:value empty missing-field bad-ping missing-id duplicate-id non-hex wrong-id noauth invalid-priority odd duplicate-field bad-down-after hidden master-timeout replicas-timeout duplicate-master-flags duplicate-flags odd-switching
      It "rejects $1 without sending FAILOVER"
        case "$1" in
          empty) override="" ;;
          missing-field) target="${target/flags$'\n'slave$'\n'/}" ;;
          bad-ping) target="${target/reply$'\n'5/reply$'\n'x}" ;;
          missing-id) target="${target/runid$'\n'cafe$'\n'/}" ;;
          duplicate-id) peer="${peer/cafe1/cafe}" ;;
          non-hex) peer="${peer/cafe1/zz}" ;;
          wrong-id) target="${target/cafe/cafe0}"; target="${target/10.0.0.2:31111/vk-1.svc:6379}" ;;
          noauth) override="NOAUTH Authentication required." ;;
          invalid-priority) peer="${peer%100}2x" ;;
          odd) target+=$'\nextra-key' ;;
          duplicate-field) target+=$'\nslave-priority\n1' ;;
          duplicate-master-flags) master_reply+=$'\nflags\nmaster' ;;
          duplicate-flags) master_reply+=$'\nflags\nmaster,failover_in_progress' ;;
          odd-switching) master_reply=$'flags\nmaster,failover_in_progress\nextra-key' ;;
          bad-down-after) master_reply="${master_reply/20000/bad}" ;;
          hidden) master_reply=$'flags\nmaster\nnum-slaves\n3\ndown-after-milliseconds\n20000' ;;
          *) scenario=$1 ;;
        esac
        When call switchover_with_candidate vk-1.svc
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
      Parameters:value invalid-id failed-id protocol-error duplicate-run-id empty-run-id
      It "aborts without biasing or dispatching ($1)"
        scenario=$1
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The stderr should include "run_id"
        The contents of file "$calls" should not include "CONFIG SET"
        The contents of file "$sends" should eq ""
      End
    End

    It "retries a transient INFO server failure before biasing"
      scenario=retry-id
      When call switchover_with_candidate vk-1.svc
      The status should be success
      The stdout should include "FAILOVER accepted"
      The contents of file "$sends" should eq "s0"
    End

    It "discards the snapshot after a failed final INFO and detects a concurrent priority change"
      scenario=retry-before-send
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stdout should include "Biasing"
      The stderr should include "candidate"
      The contents of file "$calls" should include $'sleep 1\nvk-1.svc --raw INFO server\ns0 --raw SENTINEL MASTER vk\ns0 --raw SENTINEL REPLICAS vk'
      The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
      The contents of file "$sends" should eq ""
    End

    Context "when the candidate changes or its priority cannot be confirmed"
      Parameters:value restart restart-before-send changed-priority live-priority-timeout
      It "aborts immediately and restores the original priorities ($1)"
        scenario=$1
        if [ "$1" = restart ]; then peer="${peer%100}1"; fi
        When call switchover_with_candidate vk-1.svc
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
      Parameters:value missing-current missing-candidate
      It "aborts before the first SET ($1)"
        scenario=$1
        KB_SWITCHOVER_CURRENT_FQDN=vk-10.svc
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The stderr should include "priority"
        The contents of file "$calls" should not include "CONFIG SET"
        The contents of file "$sends" should eq ""
      End
    End

    It "rejects an absent primary during kernel status discovery before capture"
      VALKEY_POD_FQDN_LIST=vk-1.svc,vk-10.svc
      When call switchover_with_candidate vk-1.svc
      The status should be failure
      The stderr should include "no primary found"
      The contents of file "$calls" should not include "CONFIG"
      The contents of file "$sends" should eq ""
    End

    It "skips a scaled-in pod in both bias and restore"
      scenario=deleted
      master_reply="${master_reply/num-slaves$'\n'2/num-slaves$'\n'1}"
      override="$target"
      When call switchover_with_candidate vk-1.svc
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
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "failed to apply the replica-priority bias on vk-1.svc"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$calls" should not include "vk-10.svc CONFIG SET"
        The contents of file "$sends" should eq ""
      End

      It "restores a live peer after its SET times out"
        scenario="peer-timeout"
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The stdout should include "Biasing"
        The stderr should include "failed to apply the replica-priority bias on vk-10.svc"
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
        When call switchover_with_candidate vk-1.svc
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
        When call switchover_with_candidate vk-1.svc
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
        When call switchover_with_candidate vk-1.svc
        The status should be failure
        The contents of file "$calls" should include "dispatch guard"
        The stdout should include "Biasing"
        The stderr should include "30s"
        The contents of file "$calls" should include "vk-1.svc CONFIG SET replica-priority 25"
        The contents of file "$sends" should eq ""
      End
    End
  End

  # ══ environment pre-checks ══════════════════════════════════════════════
  Describe "check_environment_exist()"
    It "is a no-op for a single-replica component"
      run_check() {
        ( export COMPONENT_REPLICAS="1"
          check_environment_exist )
      }
      When call run_check
      The status should be success
      The stdout should include "nothing to switch over"
    End

    It "is a no-op when the role is not primary"
      run_check() {
        ( export KB_SWITCHOVER_ROLE="secondary"
          check_environment_exist )
      }
      When call run_check
      The status should be success
      The stdout should include "switchover not for primary role"
    End
  End

  # ══ contract ═══════════════════════════════════════════════════════════
  Describe "contract"
    It "checks roles on the data plane with raw INFO replication"
      MOCK_ROLE=master
      When call valkey_role "valkey-0.h"
      The status should be success
      The stdout should eq "master"
      The contents of file "$CLI_LOG" should include "--raw INFO replication"
    End

    It "delegates the promotion to Sentinel"
      When call grep -F "SENTINEL FAILOVER" "${switchover_script}"
      The status should be success
      The stdout should include "SENTINEL FAILOVER"
    End

    It "keeps the never-promote guard for non-candidate replicas"
      When call grep -F "Preserving never-promote replica-priority=0 on" "${switchover_script}"
      The status should be success
      The stdout should include "never-promote"
    End

    It "fails closed without Sentinel"
      When call grep -F "switchover is unsupported without Sentinel" "${switchover_script}"
      The status should be success
      The stdout should include "unsupported without Sentinel"
    End
  End
End
