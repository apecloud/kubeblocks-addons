# shellcheck shell=bash
# ShellSpec invokes test helpers, CLI mocks and hooks indirectly.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "falkordb_switchover_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# shellcheck disable=SC1091
source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "FalkorDB Switchover Script Tests"
  Include ../scripts/falkordb-switchover.sh
  declare -A ORIGINAL_PRIORITIES PENDING_RESTORE
  Include $common_library_file

  init() {
    ut_mode="true"
  }
  BeforeAll "init"

  timeout() {
    [[ $1 == 3 && $2 == redis-cli ]] || return 99
    shift
    "$@"
  }

  cleanup() {
    rm -f "$common_library_file"
  }
  AfterAll 'cleanup'

  Describe "Environment Check Tests"
    Context "check_environment_exist()"
      It "should fail when no required variables are set"
        unset SENTINEL_POD_FQDN_LIST REDIS_POD_FQDN_LIST REDIS_COMPONENT_NAME KB_SWITCHOVER_ROLE
        export COMPONENT_REPLICAS="2"
        When call check_environment_exist
        The status should be failure
        The stderr should include "Required environment variable SENTINEL_POD_FQDN_LIST is not set"
        The stdout should equal ""
      End

      It "should succeed with all required variables"
        export SENTINEL_POD_FQDN_LIST="sentinel1,sentinel2"
        export REDIS_POD_FQDN_LIST="redis1,redis2"
        export REDIS_COMPONENT_NAME="redis"
        export KB_SWITCHOVER_ROLE="primary"
        export COMPONENT_REPLICAS="2"
        When call check_environment_exist
        The status should be success
        The stdout should equal ""
        The stderr should equal ""
      End

    End
  End

  Describe "FalkorDB Operation Tests"
    Context "check_redis_role()"
      setup() {
        export REDIS_DEFAULT_PASSWORD="password123"
      }
      Before 'setup'

      cleanup() {
        unset REDIS_DEFAULT_PASSWORD
      }
      After 'cleanup'

      It "should identify primary role using the explicit port"
        SERVICE_PORT=6380
        redis-cli() {
          [[ $* == *"-p 6379 INFO replication" ]] || return 1
          echo "# Replication
role:master
connected_slaves:2"
        }
        When call check_redis_role "localhost" "6379"
        The status should be success
        The output should equal "primary"
        The stderr should equal ""
      End

      It "should identify secondary role"
        redis-cli() {
          echo "# Replication
role:slave
master_host:redis-master"
        }
        When call check_redis_role "localhost" "6379"
        The status should be success
        The output should equal "secondary"
        The stderr should equal ""
      End

      It "should handle redis-cli failure"
        redis-cli() {
          return 1
        }
        When call check_redis_role "localhost" "6379"
        The status should be failure
        The stderr should include "Failed to get role info from localhost"
        The output should equal ""
      End

      It "should handle empty response"
        redis-cli() {
          echo ""
        }
        When call check_redis_role "localhost" "6379"
        The status should be failure
        The output should equal "unknown"
      End
    End

    Context "check_redis_kernel_status()"
      setup() {
        export REDIS_POD_FQDN_LIST="redis1,redis2,redis3"
        export SERVICE_PORT="6379"
      }
      Before 'setup'

      cleanup() {
        unset REDIS_POD_FQDN_LIST
        unset SERVICE_PORT
      }
      After 'cleanup'

      It "should detect single primary correctly"
        check_redis_role() {
          case "$1" in
            "redis1") echo "primary" ;;
            *) echo "secondary" ;;
          esac
        }
        When call check_redis_kernel_status
        The status should be success
        The output should equal "redis1"
        The stderr should equal ""
      End

      It "should fail when multiple primaries detected"
        check_redis_role() {
          echo "primary"
        }
        When call check_redis_kernel_status
        The status should be failure
        The stderr should include "Multiple primaries detected"
        The stdout should equal ""
      End

      It "should fail when no primary found"
        check_redis_role() {
          echo "secondary"
        }
        When call check_redis_kernel_status
        The status should be failure
        The stderr should include "No primary found"
        The stdout should equal ""
      End
    End
  End

  Describe "bounded CLI calls"
    Context "transport errors"
      Parameters
        124 124
        137 124
        143 124
        1 1
      End
      It "maps exit $1 to $2 and discards incomplete output"
        cli_rc=$1
        redis-cli() { echo OK; return "$cli_rc"; }
        When call sent_cli sent 26379 SENTINEL FAILOVER db
        The status should eq "$2"
        The stdout should be blank
      End
    End

    Context "RESP errors"
      Parameters:value 'ERR No such master' 'INPROG already running' 'NOGOODSLAVE No suitable replica'
      It "preserves the error reply ($1)"
        error_reply=$1
        redis-cli() { echo "$error_reply"; }
        When call sent_cli sent 26379 SENTINEL FAILOVER db
        The status should eq 2
        The stdout should eq "$1"
      End
    End

    It "does not run redis-cli when the call cannot fit"
      phase_deadline=1
      redis-cli() { echo "unexpected call" >&2; }
      When call sent_cli sent 26379 SENTINEL FAILOVER db
      The status should eq 3
      The stderr should be blank
      The stdout should be blank
    End

    It "uses the configured port by default"
      SERVICE_PORT=6380
      redis-cli() {
        [[ $* == *"-h localhost -p 6380 INFO replication" ]] || return 1
        printf 'role:slave\r\n'
      }
      When call check_redis_role localhost
      The status should be success
      The output should eq secondary
    End

    It "returns 3 without probing the role when the call cannot fit"
      phase_deadline=1
      redis-cli() { echo "unexpected call" >&2; }
      When call check_redis_role localhost 6379
      The status should eq 3
      The stderr should be blank
      The stdout should be blank
    End

    It "fails a role check on a timeout"
      timeout() { return 124; }
      redis-cli() { echo role:master; }
      When call check_redis_role localhost 6379
      The status should eq 1
      The stderr should include "Failed to get role info from localhost"
    End

    It "rejects RESP errors even if redis-cli succeeds"
      redis-cli() { printf 'NOAUTH Authentication required.\r\nrole:master\r\n'; }
      When call check_redis_role localhost 6379
      The status should eq 1
      The stderr should include "Failed to get role info from localhost"
    End

    check_clients() {
      data_cli pod 6380 INFO server || return 1
      sent_cli sent 26379 SENTINEL REPLICAS db || return 1
    }

    It "uses TLS and authenticates only via the environment even with production tracing"
      REDIS_CLI_TLS_CMD="--tls --insecure"
      REDIS_DEFAULT_PASSWORD="data-secret-$RANDOM"
      SENTINEL_PASSWORD="sentinel-secret-$RANDOM"
      redis-cli() {
        [[ " $* " != *" -a "* ]] || return 1
        case "$*" in
          "--tls --insecure --raw --no-auth-warning -h pod -p 6380 INFO server")
            [[ $REDISCLI_AUTH == "$REDIS_DEFAULT_PASSWORD" ]] ;;
          "--tls --insecure --raw --no-auth-warning -h sent -p 26379 SENTINEL REPLICAS db")
            [[ $REDISCLI_AUTH == "$SENTINEL_PASSWORD" ]] ;;
          *) return 1 ;;
        esac
      }
      trace_clients() {
        ut_mode=false
        # Coverage tools may redirect xtrace to a different descriptor.
        BASH_XTRACEFD=2
        set -x
        check_clients
      }
      When run trace_clients
      The status should be success
      The stderr should include data_cli
      The stderr should include sent_cli
      The stderr should not include "$REDIS_DEFAULT_PASSWORD"
      The stderr should not include "$SENTINEL_PASSWORD"
    End

    It "clears inherited auth for both clients without a password"
      export REDISCLI_AUTH=inherited
      unset REDIS_DEFAULT_PASSWORD SENTINEL_PASSWORD REDIS_CLI_TLS_CMD
      redis-cli() { [[ -z ${REDISCLI_AUTH+x} && $1 == --raw && " $* " != *" -a "* ]]; }
      When call check_clients
      The status should be success
    End
  End

  Describe "Switchover"
    setup() {
      calls=$(mktemp)
      echo 10 >"$calls.clock"
      SENTINEL_POD_FQDN_LIST=sent-0,sent-1
      REDIS_POD_FQDN_LIST=pod-0.svc,pod-1.svc,pod-10.svc
      KB_SWITCHOVER_CANDIDATE_FQDN=pod-1
      REDIS_COMPONENT_NAME=db
      SENTINEL_SERVICE_PORT=26379
      unset CUSTOM_SENTINEL_MASTER_NAME REDIS_CLI_TLS_CMD
      id0=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
      id1=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
      id2=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
      id10=cccccccccccccccccccccccccccccccccccccccc
      ghost=dddddddddddddddddddddddddddddddddddddddd
      ghost_priority=1
      ghost_flags=slave,s_down,disconnected
      info_refresh=1000
      ping_reply=300
      scenario=normal
      ORIGINAL_PRIORITIES=()
      RUN_IDS=()
      EXPECTED_PRIORITIES=()
      PENDING_RESTORE=()
      RESTORE_ATTEMPTED=false
      script_start=10
      phase_deadline=''
    }
    BeforeEach 'setup'

    teardown() {
      trap - EXIT TERM INT
      rm -f "$calls" "$calls.clock"
    }
    AfterEach 'teardown'

    # The CLI runs in command substitutions, so share time and calls via files.
    call_line() { grep -nF "$1" "$calls" | tail -1 | cut -d: -f1; }
    budget_now() { echo "$(<"$calls.clock")"; }
    sleep_when_ut_mode_false() {
      echo "$(( $(budget_now) + $1 ))" >"$calls.clock"
    }

    replica() {
      printf 'name\n%s\nrunid\n%s\nflags\n%s\nmaster-link-status\n%s\nslave-priority\n%s\ninfo-refresh\n%s\nlast-ok-ping-reply\n%s\n' \
        "$1" "$2" "$4" "$5" "$3" "${6-1000}" "${7-300}"
    }

    replicas() {
      local priority=1 flags=slave link=ok refresh=$info_refresh
      local other_priority=0 other_flags=slave
      case "$scenario" in
        stale) if [[ $(budget_now) == 10 ]]; then priority=100; fi ;;
        refreshing) if [[ $(budget_now) == 10 ]]; then refresh=40000; fi ;;
        second_round) if [[ $1 == sent-0 || $(budget_now) == 10 ]]; then refresh=40000; fi ;;
        s_down|o_down|disconnected) flags="slave,$scenario" ;;
        link_error) link=err ;;
        stale_other) other_priority=100 ;;
        down_other) other_priority=100; other_flags=slave,s_down ;;
      esac
      replica old "$ghost" "$ghost_priority" "$ghost_flags" err
      replica empty "" 1 slave ok
      replica first "$id1" "$priority" "$flags" "$link" "$refresh" "$ping_reply"
      if [[ ,$REDIS_POD_FQDN_LIST, == *,pod-2.svc,* ]]; then
        replica disabled "$id2" 0 slave ok
      fi
      if [[ $scenario != missing ]]; then
        replica last "$id10" "$other_priority" "$other_flags" ok
      fi
    }

    master_view() {
      local ip=fd00::1 port=6379 flags=master epoch=08
      case "$scenario:$1" in
        all_slow:*|precheck_timeout:sent-0) sleep_when_ut_mode_false 3; return 124 ;;
        precheck_refused:sent-0) return 1 ;;
        slow_precheck:*) sleep_when_ut_mode_false 1 ;;
        busy:sent-0) flags=master,failover_in_progress ;;
        incomplete_master:sent-0) port='' ;;
        invalid_epoch:sent-0) epoch=invalid ;;
      esac
      if grep -q FAILOVER "$calls"; then
        case "$scenario" in
          timeout_progress|eof_progress) flags=master,failover_in_progress ;;
          timeout_epoch) epoch=09 ;;
          timeout_ip) ip=fd00::2 ;;
          timeout_port) port=6380 ;;
          timeout_lost) sleep_when_ut_mode_false 3; return 124 ;;
          timeout_delayed) if (( $(budget_now) >= 14 )); then flags=master,failover_in_progress; fi ;;
          timeout_sparse) port=''; flags=master,not_failover_in_progress ;;
        esac
      fi
      printf 'name\ndb\nip\n%s\nport\n%s\nflags\n%s\nconfig-epoch\n%s\n' "$ip" "$port" "$flags" "$epoch"
    }

    redis-cli() {
      local host=$4
      shift 6
      echo "$(budget_now) $host $*" >>"$calls"
      case "$*" in
        "INFO replication")
          if grep -q FAILOVER "$calls"; then
            case "$scenario:$host" in
              timeout_promoted:pod-1.svc|eof_promoted:pod-1.svc)
                if (( $(budget_now) < 14 )); then echo role:slave; else echo role:master; fi ;;
              timeout_promoted:pod-0.svc|eof_promoted:pod-0.svc|timeout_demotion:pod-0.svc)
                if (( $(budget_now) < 14 )); then echo role:master; else echo role:slave; fi ;;
              timeout_partition*:pod-10.svc) echo role:master ;;
              timeout_partition_lost:pod-0.svc) return 1 ;;
              timeout_new_primary_expired:pod-10.svc) echo role:master ;;
              timeout_new_primary_offline:pod-10.svc) return 1 ;;
              timeout_multi:pod-10.svc)
                if (( $(budget_now) < 14 )); then echo role:master; else echo role:slave; fi ;;
              timeout_lost:pod-0.svc|timeout_new_primary*:pod-0.svc|eof_new_primary:pod-0.svc|timeout_multi:pod-0.svc) echo role:slave ;;
              timeout_lost:pod-1.svc|timeout_new_primary*:pod-1.svc|eof_new_primary:pod-1.svc|timeout_demotion:pod-1.svc|timeout_multi:pod-1.svc) echo role:master ;;
              timeout_*:pod-0.svc|eof_*:pod-0.svc) echo role:master ;;
              timeout_*:*|eof_*:*) echo role:slave ;;
              lost_candidate:pod-1.svc) return 124 ;;
              lost_candidate:pod-10.svc|unpromoted:pod-10.svc) echo role:master ;;
              unpromoted:pod-1.svc) echo role:slave ;;
              delayed_demotion:pod-0.svc)
                if (( $(budget_now) < 12 )); then echo role:master; else echo role:slave; fi ;;
              dual_primary:pod-0.svc|other_primary:pod-10.svc) echo role:master ;;
              old_primary_timeout:pod-0.svc) return 124 ;;
              old_primary_unknown:pod-0.svc) echo role:unknown ;;
              slow_candidate:pod-1.svc) sleep_when_ut_mode_false 2; echo role:master ;;
              slow_demotion:pod-0.svc) sleep_when_ut_mode_false 2; echo role:slave ;;
              *:pod-1.svc) echo role:master ;;
              *) echo role:slave ;;
            esac
          elif [[ $scenario == timeout_partition* && $host == pod-10.svc ]]; then
            return 1
          elif [[ $host == pod-0.svc ]]; then
            echo role:master
          else
            echo role:slave
          fi ;;
        "CONFIG GET replica-priority")
          echo replica-priority
          if [[ $scenario == nonnumeric ]]; then echo 1a; return 0; fi
          case "$host" in
            pod-1.svc|pod-2.svc) echo 0 ;;
            pod-10.svc) echo 50 ;;
            *) echo 100 ;;
          esac
          # Even a valid-looking reply must be ignored on a transport failure.
          [[ $scenario != failed_get ]] ;;
        "INFO server")
          echo "# Server"
          case "$host" in
            pod-0.svc) echo "run_id:$id0" ;;
            pod-1.svc) echo "run_id:$id1" ;;
            pod-2.svc) echo "run_id:$id2" ;;
            pod-10.svc) echo "run_id:$id10" ;;
          esac ;;
        "CONFIG SET replica-priority "*)
          case "$scenario:$host:$4" in
            slow_restore:pod-1.svc:0) sleep_when_ut_mode_false 3; return 124 ;;
            reloading:pod-10.svc:50)
              if (( $(budget_now) < script_start + 6 )); then echo "LOADING dataset"; return 0; fi ;;
            unreachable:pod-1.svc:0|lost_candidate:pod-1.svc:0) return 124 ;;
            empty_restore:pod-1.svc:0) return 0 ;;
            timed_out:pod-1.svc:1) return 124 ;;
          esac
          printf 'OK\r\n' ;;
        "SENTINEL REPLICAS "*)
          case "$scenario:$host" in
            fallback:sent-0) echo "ERR No such master" ;;
            empty:sent-0) replica empty "" 100 slave ok ;;
            incomplete:sent-0) replica last "$id10" 0 slave ok ;;
            slow:sent-0) sleep_when_ut_mode_false 3; return 124 ;;
            *) replicas "$host" ;;
          esac ;;
        "SENTINEL MASTER "*) master_view "$host" ;;
        "SENTINEL FAILOVER "*)
          case "$scenario:$host" in
            timeout_*:*) sleep_when_ut_mode_false 3; return 124 ;;
            inprog:sent-0) echo "INPROG Failover already in progress" ;;
            inprog_short:sent-0) echo INPROG ;;
            nogoodslave:sent-0) echo "NOGOODSLAVE No suitable replica" ;;
            eof_*:sent-0) return 1 ;;
            rejected:*) echo "OK"; echo "unexpected" ;;
            fallback:sent-0) echo "ERR No such master" ;;
            *) echo OK ;;
          esac ;;
        *) return 1 ;;
      esac
    }

    Context "parse_sentinel_master()"
      parse_master() { printf '%b' "$1" | parse_sentinel_master; }

      It "reads the master address, flags and config epoch"
        When call parse_master 'name\ndb\nip\nfd00::1\nflags\nmaster\nport\n6379\nconfig-epoch\n0\n'
        The stdout should eq $'fd00::1\t6379\tmaster\t0'
      End

      It "keeps four columns for empty and missing fields"
        When call parse_master 'name\ndb\nip\n\nflags\nmaster\n'
        The stdout should eq $'-\t-\tmaster\t-'
      End

      It "ignores a reply without a name"
        When call parse_master 'ip\nfd00::1\nport\n6379\n'
        The stdout should be blank
      End

      It "ignores a truncated reply"
        When call parse_master 'name\ndb\nip\nfd00::1\nport\n'
        The stdout should be blank
      End
    End

    It "parses real and stale replicas, skips empty runids and flushes the last record"
      parse_view() { replicas | parse_sentinel_replicas; }
      When call parse_view
      The status should be success
      The lines of stdout should eq 3
      The line 1 of stdout should eq "$ghost"$'\t1\tslave,s_down,disconnected\terr\t1000\t300'
      The line 2 of stdout should eq "$id1"$'\t1\tslave\tok\t1000\t300'
      The line 3 of stdout should eq "$id10"$'\t0\tslave\tok\t1000\t300'
    End

    It "keeps six columns for empty and omitted replica fields"
      parse_sparse_view() {
        {
          replica first "$id1" 1 slave ok
          printf 'name\nsparse\nrunid\n%s\nflags\n\ninfo-refresh\n\n' "$id10"
        } | parse_sentinel_replicas
      }
      When call parse_sparse_view
      The status should be success
      The line 2 of stdout should eq "$id10"$'\t-\t-\t-\t-\t-'
    End

    Context "candidate and priority selection"
      It "resolves a DNS prefix without matching pod-10"
        When call resolve_candidate_pod
        The status should be success
        The variable CANDIDATE_POD should eq pod-1.svc
      End

      Parameters:value 'pod-0.svc,pod-10.svc' 'pod-1.a,pod-1.b'
      It "rejects missing or ambiguous candidates in $1 before any writes"
        REDIS_POD_FQDN_LIST=$1
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "pod-1"
        The contents of file "$calls" should be blank
      End
    End

    It "rejects an exact match that is already primary"
      KB_SWITCHOVER_CANDIDATE_FQDN=pod-0.svc
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "not in secondary role"
      The contents of file "$calls" should not include "CONFIG SET"
    End

    Context "snapshot validation"
      Parameters:value failed_get nonnumeric bad_id
      It "stops before writes on a failed or invalid snapshot ($1)"
        scenario=$1
        if [[ $scenario == bad_id ]]; then id10=invalid; fi
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "pod-"
        The contents of file "$calls" should not include "CONFIG SET"
      End
    End

    prepare_priorities() {
      resolve_candidate_pod || return 1
      ORIGINAL_PRIORITIES=([pod-0.svc]=80 [pod-1.svc]=$1 [pod-10.svc]=50 [pod-2.svc]=0 [pod-3.svc]=100)
      apply_candidate_priorities pod-0.svc
    }

    It "enables a disabled candidate and disables only the other eligible replicas"
      REDIS_POD_FQDN_LIST+=,pod-2.svc,pod-3.svc
      When call prepare_priorities 0
      The status should be success
      The value "${#PENDING_RESTORE[@]}" should eq 3
      The value "${PENDING_RESTORE[pod-1.svc]+pending}" should eq pending
      The value "${PENDING_RESTORE[pod-10.svc]+pending}" should eq pending
      The value "${PENDING_RESTORE[pod-3.svc]+pending}" should eq pending
      The value "${#EXPECTED_PRIORITIES[@]}" should eq 4
      The value "${EXPECTED_PRIORITIES[pod-1.svc]}" should eq 1
      The value "${EXPECTED_PRIORITIES[pod-10.svc]}" should eq 0
      The value "${EXPECTED_PRIORITIES[pod-2.svc]}" should eq 0
      The value "${EXPECTED_PRIORITIES[pod-3.svc]}" should eq 0
      The value "$(grep -c 'CONFIG SET' "$calls")" should eq 3
      The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 1"
      The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 0"
      The contents of file "$calls" should include "pod-3.svc CONFIG SET replica-priority 0"
    End

    It "keeps a candidate's nonzero priority without writing it"
      When call prepare_priorities 100
      The status should be success
      The value "${EXPECTED_PRIORITIES[pod-1.svc]}" should eq 100
      The value "${#PENDING_RESTORE[@]}" should eq 1
      The contents of file "$calls" should eq "10 pod-10.svc CONFIG SET replica-priority 0"
    End

    It "disables competing replicas before FAILOVER and restores after candidate promotion"
      REDIS_POD_FQDN_LIST+=,pod-2.svc
      When call switchover_with_candidate
      The status should be success
      Assert test "$(call_line 'pod-10.svc CONFIG SET replica-priority 0')" -lt "$(call_line 'SENTINEL FAILOVER')"
      Assert test "$(call_line 'SENTINEL FAILOVER')" -lt "$(call_line 'pod-1.svc INFO replication')"
      Assert test "$(call_line 'pod-1.svc INFO replication')" -lt "$(call_line 'pod-10.svc CONFIG SET replica-priority 50')"
      Assert test "$(call_line 'pod-1.svc INFO replication')" -lt "$(call_line 'pod-1.svc CONFIG SET replica-priority 0')"
      The contents of file "$calls" should not include "pod-2.svc CONFIG SET"
      The value "${#PENDING_RESTORE[@]}" should eq 0
    End

    It "restores even a timed-out SET and retries the write only once"
      scenario=timed_out
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "pod-1.svc"
      The value "$(grep -c 'pod-1.svc CONFIG SET replica-priority 1$' "$calls")" should eq 2
      The contents of file "$calls" should include "11 pod-1.svc CONFIG SET replica-priority 0"
      The contents of file "$calls" should not include FAILOVER
    End

    It "polls both Sentinels again as needed when candidate priority is stale"
      scenario=stale
      When call switchover_with_candidate
      The status should be success
      The variable SYNCED_SENTINEL should eq sent-0
      The value "$(grep -c 'sent-0 SENTINEL REPLICAS' "$calls")" should eq 2
      The value "$(grep -c 'sent-1 SENTINEL REPLICAS' "$calls")" should eq 1
      The contents of file "$calls" should include "11 sent-0 SENTINEL FAILOVER db"
    End

    Context "candidate freshness"
      Parameters
        40000 300 info-refresh
        20001 300 info-refresh
        invalid 300 info-refresh
        1000 6000 last-ok-ping-reply
        1000 2001 last-ok-ping-reply
        1000 invalid last-ok-ping-reply
      End
      It "rejects stale or invalid timestamps (INFO $1, ping $2) and restores"
        info_refresh=$1
        ping_reply=$2
        sync_budget=4
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "sentinel priority sync timed out: sent-1: candidate $3"
        The contents of file "$calls" should not include FAILOVER
        The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
      End
    End

    It "accepts the inclusive INFO and ping freshness limits"
      info_refresh=20000
      ping_reply=2000
      When call switchover_with_candidate
      The status should be success
      The contents of file "$calls" should include "10 sent-0 SENTINEL FAILOVER db"
    End

    It "waits until the candidate INFO refreshes in the next round"
      scenario=refreshing
      When call switchover_with_candidate
      The status should be success
      The contents of file "$calls" should include "11 sent-0 SENTINEL FAILOVER db"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
    End

    It "blocks an eligible replica outside the pod list and reports its run ID"
      ghost_flags=slave
      sync_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "eligible non-candidate replica $ghost priority 1"
      The contents of file "$calls" should not include FAILOVER
    End

    Context "ineligible replicas outside the pod list"
      Parameters
        slave,s_down 1
        slave,o_down 1
        slave,disconnected 1
        slave 0
      End
      It "ignores an extra replica with flags $1 and priority $2"
        ghost_flags=$1
        ghost_priority=$2
        When call switchover_with_candidate
        The status should be success
        The value "$(grep -c FAILOVER "$calls")" should eq 1
      End
    End

    It "blocks a known replica that still has a nonzero priority"
      scenario=stale_other
      sync_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "eligible non-candidate replica $id10 priority 100"
      The contents of file "$calls" should not include FAILOVER
    End

    It "requires priority sync even when a known replica is down"
      scenario=down_other
      sync_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "pod-10.svc priority not synced"
      The contents of file "$calls" should not include FAILOVER
    End

    Context "Sentinel selection"
      Parameters:value fallback empty incomplete
      It "handles $1 and sends exactly one FAILOVER to the synced Sentinel"
        scenario=$1
        CUSTOM_SENTINEL_MASTER_NAME=custom
        When call switchover_with_candidate
        The status should be success
        The variable SYNCED_SENTINEL should eq sent-1
        The contents of file "$calls" should include "10 sent-0 SENTINEL REPLICAS custom"
        The contents of file "$calls" should include "10 sent-1 SENTINEL REPLICAS custom"
        The contents of file "$calls" should include "10 sent-1 SENTINEL FAILOVER custom"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    It "selects sent-1 in the second round while sent-0 remains stale"
      scenario=second_round
      When call switchover_with_candidate
      The status should be success
      The variable SYNCED_SENTINEL should eq sent-1
      The value "$(grep -c 'sent-0 SENTINEL REPLICAS' "$calls")" should eq 2
      The value "$(grep -c 'sent-1 SENTINEL REPLICAS' "$calls")" should eq 2
      The contents of file "$calls" should include "11 sent-1 SENTINEL FAILOVER db"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
    End

    Context "sync deadline"
      Parameters:value s_down o_down disconnected link_error missing
      It "restores without failover on $1 and stops polling when no call fits"
        scenario=$1
        sync_budget=4
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "sentinel priority sync timed out"
        The contents of file "$calls" should not include FAILOVER
        The value "$(grep -c 'sent-0 SENTINEL REPLICAS' "$calls")" should eq 2
        The value "$(grep -c 'sent-1 SENTINEL REPLICAS' "$calls")" should eq 2
        The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
        The value "$(budget_now)" should eq 11
      End
    End

    It "stops before sent-1 when a slow sent-0 leaves too little sync budget"
      scenario=slow
      sync_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should eq "sentinel priority sync timed out"
      The value "$(grep -c 'sent-0 SENTINEL REPLICAS' "$calls")" should eq 1
      The contents of file "$calls" should not include sent-1
      The contents of file "$calls" should not include FAILOVER
      The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
      The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
      The value "$(budget_now)" should eq 13
    End

    Context "unknown candidate FAILOVER outcome"
      Parameters
        timeout_promoted "timed out" 13
        eof_promoted "connection failed" 10
      End
      It "waits for sole candidate promotion before restoring after $1"
        scenario=$1
        When call switchover_with_candidate
        The status should be success
        The stderr should include "sentinel failover $2 on sent-0; verifying candidate promotion"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        Assert test "$(call_line 'SENTINEL FAILOVER')" -lt "$(call_line "$3 pod-1.svc INFO replication")"
        The contents of file "$calls" should include "14 pod-1.svc INFO replication"
        The contents of file "$calls" should include "14 pod-0.svc INFO replication"
        Assert test "$(call_line '14 pod-10.svc INFO replication')" -lt "$(call_line 'pod-1.svc CONFIG SET replica-priority 0')"
        Assert test "$(call_line '14 pod-10.svc INFO replication')" -lt "$(call_line 'pod-10.svc CONFIG SET replica-priority 50')"
        Assert test "$(budget_now)" -le "$((script_start + 55))"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    Context "unconfirmed candidate FAILOVER"
      Parameters
        timeout_unaccepted "timed out"
        eof_unaccepted "connection failed"
      End
      It "waits out the work budget and restores both priorities after $1"
        scenario=$1
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "sentinel failover $2 on sent-0"
        The stderr should include "candidate promotion timed out"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        Assert test "$(call_line '52 pod-1.svc INFO replication')" -lt "$(call_line '52 pod-1.svc CONFIG SET replica-priority 0')"
        The contents of file "$calls" should include "52 pod-10.svc CONFIG SET replica-priority 50"
        Assert test "$(budget_now)" -le "$((script_start + 55))"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    Context "candidate failover rejection"
      Parameters:value inprog nogoodslave
      It "restores immediately without polling after $1"
        scenario=$1
        When call switchover_with_candidate
        The status should eq 1
        The stderr should eq "sentinel failover failed"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        Assert test "$(call_line 'INFO replication')" -lt "$(call_line 'SENTINEL FAILOVER')"
        The contents of file "$calls" should include "10 pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "10 pod-10.svc CONFIG SET replica-priority 50"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    It "rejects a non-OK FAILOVER without retrying and restores the original priorities"
      scenario=rejected
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "sentinel failover failed"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
      The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
    End

    It "reports promotion and restore failures when the candidate disappears and pod-10 takes over"
      scenario=lost_candidate
      work_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "Failed to get role info from pod-1.svc"
      The stderr should include "candidate promotion timed out"
      The stderr should include "failed to restore replica-priority for pod-1.svc"
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
    End

    It "times out and restores both priorities when pod-10 becomes primary but the candidate stays a replica"
      scenario=unpromoted
      work_budget=4
      When call switchover_with_candidate
      The status should eq 1
      The stderr should include "candidate promotion timed out"
      The contents of file "$calls" should include "11 pod-1.svc INFO replication"
      The value "$(grep -c 'pod-10.svc INFO replication' "$calls")" should eq 1
      The contents of file "$calls" should include "pod-1.svc CONFIG SET replica-priority 0"
      The contents of file "$calls" should include "pod-10.svc CONFIG SET replica-priority 50"
      The value "$(budget_now)" should eq 11
    End

    It "waits for the old primary to demote before restoring priorities and reporting success"
      scenario=delayed_demotion
      When call switchover_with_candidate
      The status should be success
      The stderr should be blank
      The value "$(grep -c FAILOVER "$calls")" should eq 1
      The contents of file "$calls" should include "11 pod-0.svc INFO replication"
      The contents of file "$calls" should include "12 pod-1.svc INFO replication"
      Assert test "$(call_line '12 pod-0.svc INFO replication')" -lt "$(call_line 'pod-1.svc CONFIG SET replica-priority 0')"
      Assert test "$(call_line '12 pod-0.svc INFO replication')" -lt "$(call_line 'pod-10.svc CONFIG SET replica-priority 50')"
      The value "${#PENDING_RESTORE[@]}" should eq 0
    End

    Context "sole primary verification"
      Parameters
        dual_primary 'Multiple primaries detected'
        other_primary 'Multiple primaries detected'
        old_primary_timeout 'could not confirm pod-0.svc is secondary'
        old_primary_unknown 'could not confirm pod-0.svc is secondary'
      End
      It "times out and restores both priorities when the candidate is primary but verification fails ($1)"
        scenario=$1
        work_budget=4
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "candidate promotion timed out: $2"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should include "11 pod-0.svc INFO replication"
        The contents of file "$calls" should include "11 pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "11 pod-10.svc CONFIG SET replica-priority 50"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    Context "promotion deadline"
      Parameters
        slow_candidate pod-0.svc
        slow_demotion pod-10.svc
      End
      It "fails and restores without probing $2 when the previous probe leaves too little budget"
        scenario=$1
        work_budget=4
        When call switchover_with_candidate
        The status should eq 1
        The stderr should include "candidate promotion timed out"
        The stderr should not include "Failed to get role info"
        # Only the preflight probe should have reached this pod.
        The value "$(grep -Fc "$2 INFO replication" "$calls")" should eq 1
        The contents of file "$calls" should include "12 pod-1.svc CONFIG SET replica-priority 0"
        The contents of file "$calls" should include "12 pod-10.svc CONFIG SET replica-priority 50"
        The value "${#PENDING_RESTORE[@]}" should eq 0
      End
    End

    It "uses the restore window after work ends and stops at the absolute deadline"
      scenario=slow_restore
      PENDING_RESTORE=([pod-1.svc]=1 [pod-10.svc]=1)
      ORIGINAL_PRIORITIES=([pod-1.svc]=0 [pod-10.svc]=50)
      phase_deadline=55
      echo 62 >"$calls.clock"
      When call restore_priorities
      The status should eq 1
      The stderr should include "failed to restore replica-priority for pod-1.svc (original=0)"
      The stderr should include "failed to restore replica-priority for pod-10.svc (original=50)"
      The contents of file "$calls" should eq "62 pod-1.svc CONFIG SET replica-priority 0"
      The value "$(budget_now)" should eq 65
    End

    It "does not attempt a restore with less than three seconds left"
      PENDING_RESTORE=([pod-1.svc]=1)
      ORIGINAL_PRIORITIES=([pod-1.svc]=0)
      echo 63 >"$calls.clock"
      When call restore_priorities
      The status should eq 1
      The stderr should include "failed to restore replica-priority for pod-1.svc"
      The contents of file "$calls" should be blank
    End

    It "retries only the reloading replica until it recovers after six seconds"
      scenario=reloading
      When call switchover_with_candidate
      The status should be success
      The stderr should be blank
      The value "$(grep -c 'pod-1.svc CONFIG SET replica-priority 0' "$calls")" should eq 1
      The value "$(grep -c 'pod-10.svc CONFIG SET replica-priority 50' "$calls")" should eq 7
      The value "$(tail -1 "$calls")" should eq "16 pod-10.svc CONFIG SET replica-priority 50"
      The value "${#PENDING_RESTORE[@]}" should eq 0
      The value "$(budget_now)" should eq 16
    End

    Context "bounded restore"
      Parameters:value unreachable empty_restore
      It "retries $1 until no further call fits without repeating successful restores on EXIT"
        scenario=$1
        When run switchover_with_candidate
        The status should eq 1
        The stderr should eq "failed to restore replica-priority for pod-1.svc (original=0)"
        # Calls start immediately at 10 and run every second through 62 (deadline 65, timeout 3).
        The value "$(grep -c 'pod-1.svc CONFIG SET replica-priority 0' "$calls")" should eq 53
        The value "$(grep -c 'pod-10.svc CONFIG SET replica-priority 50' "$calls")" should eq 1
        The value "$(tail -1 "$calls")" should eq "62 pod-1.svc CONFIG SET replica-priority 0"
        The value "$(budget_now)" should eq 62
      End
    End

    Context "restore guard"
      exit_after_set() {
        resolve_candidate_pod || exit 1
        record_priorities_and_runids || exit 1
        arm_restore_guard
        apply_candidate_priorities pod-0.svc || exit 1
        if [[ $scenario == explicit ]]; then restore_priorities || exit 1; fi
        exit "$1"
      }

      It "restores on unexpected exit without masking failure"
        When run exit_after_set 1
        The status should eq 1
        The value "$(grep -c 'pod-1.svc CONFIG SET replica-priority 0' "$calls")" should eq 1
      End

      It "does not restore twice after an explicit restore"
        scenario=explicit
        When run exit_after_set 0
        The status should be success
        The value "$(grep -c 'pod-1.svc CONFIG SET replica-priority 0' "$calls")" should eq 1
      End

      It "changes a successful exit to failure if the guard cannot restore"
        scenario=unreachable
        When run exit_after_set 0
        The status should eq 1
        The stderr should include "failed to restore replica-priority for pod-1.svc"
      End
    End

    Context "switchover_without_candidate()"
      It "starts failover on the first available Sentinel"
        When call switchover_without_candidate
        The status should be success
        The stdout should include "Sentinel failover started with sent-0"
        The contents of file "$calls" should not include "CONFIG SET"
      End

      Context "unknown FAILOVER outcome"
        Parameters
          timeout_progress 13 1 13 "timed out"
          timeout_new_primary 13 2 13 "timed out"
          timeout_lost 16 2 13 "timed out"
          timeout_delayed 14 2 13 "timed out"
          timeout_demotion 14 3 13 "timed out"
          timeout_multi 14 3 13 "timed out"
          eof_progress 10 1 10 "connection failed"
          eof_new_primary 10 2 10 "connection failed"
        End
        It "confirms $1 without resending or switching Sentinels"
          scenario=$1
          CUSTOM_SENTINEL_MASTER_NAME=custom
          When call switchover_without_candidate
          The status should be success
          The stderr should include "Sentinel failover $5 on sent-0; verifying failover state and primary"
          The stdout should include "Confirmed"
          The value "$(grep -c FAILOVER "$calls")" should eq 1
          The contents of file "$calls" should include "10 sent-0 SENTINEL MASTER custom"
          The contents of file "$calls" should include "10 sent-0 SENTINEL FAILOVER custom"
          Assert test "$(call_line 'SENTINEL FAILOVER')" -lt "$(call_line "$4 sent-0 SENTINEL MASTER custom")"
          The contents of file "$calls" should not include sent-1
          The value "$(grep -c 'pod-0.svc INFO replication' "$calls")" should eq "$3"
          The value "$(budget_now)" should eq "$2"
        End
      End

      It "does not confirm a primary when the last role probe runs out of budget before dispatch"
        scenario=timeout_new_primary_expired
        work_budget=6
        budget_now() {
          # The outer check sees 13, then the last probe sees 14 with only two seconds left.
          echo "$(<"$calls.clock")"
          if grep -q '13 pod-1.svc INFO replication' "$calls"; then
            echo 14 >"$calls.clock"
          fi
        }
        When call switchover_without_candidate
        The status should eq 1
        The stdout should not include "Confirmed new primary"
        The stderr should include "Sentinel failover outcome unknown on sent-0"
        The stderr should not include "Failed to get role info from pod-10.svc"
        The contents of file "$calls" should include "13 pod-1.svc INFO replication"
        The value "$(grep -c 'pod-10.svc INFO replication' "$calls")" should eq 1
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should not include sent-1
      End

      It "confirms a unique new primary when the last role probe reaches an offline replica"
        scenario=timeout_new_primary_offline
        When call switchover_without_candidate
        The status should be success
        The stdout should include "Confirmed new primary pod-1.svc"
        The stderr should include "Failed to get role info from pod-10.svc"
        The contents of file "$calls" should include "13 pod-10.svc INFO replication"
        The value "$(grep -c FAILOVER "$calls")" should eq 1
        The contents of file "$calls" should not include sent-1
      End

      Context "unconfirmed FAILOVER"
        Parameters:value timeout_unaccepted timeout_sparse eof_unaccepted timeout_epoch timeout_ip timeout_port
        It "fails within budget without retrying for $1"
          scenario=$1
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "Sentinel failover outcome unknown on sent-0; could not confirm failover or primary change"
          The value "$(grep -c FAILOVER "$calls")" should eq 1
          The contents of file "$calls" should not include sent-1
          The value "$(budget_now)" should eq "$((script_start + work_budget - 3))"
        End
      End

      Context "a partitioned primary returns during verification"
        Parameters:value timeout_partition timeout_partition_lost
        It "requires the initial primary to demote before accepting another primary ($1)"
          scenario=$1
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "Failed to get role info from pod-10.svc"
          The stderr should include "Sentinel failover outcome unknown on sent-0"
          The stdout should be blank
          The value "$(grep -c FAILOVER "$calls")" should eq 1
          The contents of file "$calls" should not include sent-1
          The value "$(grep -c 'pod-10.svc INFO replication' "$calls")" should eq 1
          The value "$(budget_now)" should eq "$((script_start + work_budget - 3))"
        End
      End

      Context "definite FAILOVER failures"
        Parameters:value fallback nogoodslave
        It "falls back to the next Sentinel on $1"
          scenario=$1
          When call switchover_without_candidate
          The status should be success
          The stdout should include "Sentinel failover started with sent-1"
          The contents of file "$calls" should include "10 sent-0 SENTINEL FAILOVER db"
          The contents of file "$calls" should include "10 sent-1 SENTINEL FAILOVER db"
          The value "$(grep -c FAILOVER "$calls")" should eq 2
        End
      End

      Context "unusable preflight"
        Parameters:value precheck_timeout precheck_refused incomplete_master invalid_epoch
        It "skips sent-0 on $1 before sending FAILOVER"
          scenario=$1
          When call switchover_without_candidate
          The status should be success
          The stdout should include "Sentinel failover started with sent-1"
          The contents of file "$calls" should include "sent-0 SENTINEL MASTER db"
          The contents of file "$calls" should not include "sent-0 SENTINEL FAILOVER"
          The value "$(grep -c FAILOVER "$calls")" should eq 1
        End
      End

      Context "concurrent failover"
        Parameters
          busy 0
          inprog 1
          inprog_short 1
        End
        It "stops immediately on $1"
          scenario=$1
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "Sentinel failover already in progress on sent-0"
          The value "$(grep -c FAILOVER "$calls")" should eq "$2"
          The contents of file "$calls" should not include sent-1
        End
      End

      It "bounds three rounds of read timeouts and sleeps only between rounds"
        scenario=all_slow
        SENTINEL_POD_FQDN_LIST+=,sent-2
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "All Sentinel failover attempts failed"
        The contents of file "$calls" should not include FAILOVER
        The value "$(grep -c 'SENTINEL MASTER' "$calls")" should eq 9
        The value "$(budget_now)" should eq 47
        Assert test "$(budget_now)" -le "$((script_start + work_budget))"
      End

      Context "verification budget"
        Parameters
          normal 5 0
          slow_precheck 6 1
        End
        It "does not send FAILOVER with insufficient time before or after preflight ($1)"
          scenario=$1
          work_budget=$2
          When call switchover_without_candidate
          The status should eq 1
          The stderr should include "budget exhausted"
          The value "$(grep -c 'SENTINEL MASTER' "$calls")" should eq "$3"
          The contents of file "$calls" should not include FAILOVER
        End
      End

      It "skips retry sleep when another round cannot fit"
        scenario=rejected
        work_budget=10
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "All Sentinel failover attempts failed"
        The value "$(grep -c FAILOVER "$calls")" should eq 2
        The value "$(budget_now)" should eq 10
      End

      It "fails when the initial status check fails"
        check_redis_kernel_status() { return 1; }
        When call switchover_without_candidate
        The status should eq 1
        The contents of file "$calls" should be blank
      End

      It "fails when all Sentinels reject failover"
        scenario=rejected
        When call switchover_without_candidate
        The status should eq 1
        The stderr should include "All Sentinel failover attempts failed"
        The value "$(grep -c FAILOVER "$calls")" should eq 6
        The value "$(budget_now)" should eq 20
      End
    End
  End
End
