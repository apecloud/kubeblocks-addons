# shellcheck shell=bash
# shellcheck disable=SC2034

validate_shell_type_and_version bash 4 &>/dev/null || exit 0
source ./utils.sh
common_library_file=$(mktemp)
generate_common_library "$common_library_file"

Describe "FalkorDB Sentinel memberLeave"
  Include "$common_library_file"
  Include ../scripts/falkordb-sent-member-leave.sh
  AfterAll 'rm -f "$common_library_file"'

  setup() {
    ut_mode=true
    calls=$(mktemp)
    echo 0 >"$calls.clock"
    KB_LEAVE_MEMBER_POD_NAME=s-2
    KB_LEAVE_MEMBER_POD_FQDN=s-2.svc
    SENTINEL_POD_FQDN_LIST=s-0.svc,s-1.svc,s-2.svc
    unset SENTINEL_SERVICE_PORT SENTINEL_PASSWORD REDISCLI_AUTH REDIS_CLI_TLS_CMD
    id0=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    id1=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    old=cccccccccccccccccccccccccccccccccccccccc
    scenario=clean
  }
  BeforeEach 'setup'
  AfterEach 'rm -f "$calls" "$calls.clock"'

  # Share simulated time with the CLI's command substitution.
  budget_now() { echo "$(<"$calls.clock")"; }
  sleep_when_ut_mode_false() {
    echo "$(( $(budget_now) + $1 ))" >"$calls.clock"
  }

  It "uses the default port for bare FQDNs and excludes the leaving pod by name"
    KB_LEAVE_MEMBER_POD_FQDN=s-2.other
    When call parse_sentinel_env
    The status should be success
    The variable sentinel_port should eq 26379
    The variable survivor_hosts[*] should eq "s-0.svc s-1.svc"
    The variable survivor_ports[*] should eq "26379 26379"
  End

  It "keeps each explicit port separate from the service port"
    SENTINEL_SERVICE_PORT=3000
    SENTINEL_POD_FQDN_LIST=s-2.svc:3002,s-0.svc:3001,s-1.svc
    When call parse_sentinel_env
    The status should be success
    The variable leave_fqdn should eq s-2.svc
    The variable sentinel_port should eq 3002
    The variable survivor_ports[*] should eq "3001 3000"
  End

  It "uses the service port if the list already excludes the leaving pod"
    SENTINEL_SERVICE_PORT=3000
    SENTINEL_POD_FQDN_LIST=s-0.svc:3001
    When call parse_sentinel_env
    The status should be success
    The variable sentinel_port should eq 3000
  End

  Context "environment"
    Parameters:value KB_LEAVE_MEMBER_POD_NAME KB_LEAVE_MEMBER_POD_FQDN SENTINEL_POD_FQDN_LIST
    It "rejects missing $1"
      unset "$1"
      When call sentinel_member_leave
      The status should eq 1
      The stderr should include "$1"
    End
  End

  Describe "sent_cli"
    timeout() {
      [[ $1 == 3 && $2 == redis-cli ]] || return 99
      shift
      "$@"
    }

    It "passes authentication only in the environment and keeps AUTH warnings out of stdout"
      SENTINEL_PASSWORD="test-$RANDOM"
      REDIS_CLI_TLS_CMD="--tls --insecure"
      redis-cli() {
        [[ $REDISCLI_AUTH == "$SENTINEL_PASSWORD" ]] || return 97
        [[ $* == "--tls --insecure --raw --no-auth-warning -h s-0.svc -p 26379 SENTINEL MASTERS" ]] || return 98
        echo "AUTH failed" >&2
        printf 'name\r\nmain\r\n'
      }
      When call sent_cli s-0.svc 26379 SENTINEL MASTERS
      The status should be success
      The line 1 of stdout should eq name
      The line 2 of stdout should eq main
      The stderr should eq "AUTH failed"
    End

    It "does not send empty AUTH or add TLS arguments and accepts OK"
      SENTINEL_PASSWORD=''
      redis-cli() {
        [[ -z ${REDISCLI_AUTH+x} && $1 == --raw ]] || return 97
        echo OK
      }
      When call sent_cli s-0.svc 26379 SENTINEL REMOVE main
      The status should be success
      The stdout should eq OK
    End

    It "leaves empty MASTERS output empty"
      redis-cli() { return 0; }
      When call sent_cli s-0.svc 26379 SENTINEL MASTERS
      The status should be success
      The stdout should be blank
    End

    It "classifies nonzero command exits as transport failures"
      redis-cli() { return 124; }
      When call sent_cli s-0.svc 26379 SENTINEL MASTERS
      The status should eq 1
    End

    It "preserves RESP errors with a distinct status"
      redis-cli() { printf 'NOPERM denied\r\n'; }
      When call sent_cli s-0.svc 26379 SENTINEL MASTERS
      The status should eq 2
      The stdout should eq "NOPERM denied"
    End
  End

  Describe "shared action budget"
    # Simulate three-second network calls without bypassing the real sent_cli.
    timeout() {
      local host=$6 command=${10}
      printf '%s %s %s\n' "$(budget_now)" "$host" "$command" >>"$calls"
      case "$host $command" in
        "s-2.svc MASTERS")
          if [[ $scenario == unreachable ]]; then
            sleep_when_ut_mode_false "$1"
            return 124
          fi ;;
        "s-0.svc MYID") echo "$id0" ;;
        "s-1.svc MYID") echo "$id1" ;;
        *" MASTERS") printf 'name\nmain\n' ;;
        *" RESET") echo 1 ;;
        *" SENTINELS")
          if ! grep -q "$host RESET" "$calls"; then
            printf 'runid\n%s\n' "$old"
            return 0
          fi
          sleep_when_ut_mode_false "$1"
          if [[ $host == s-0.svc ]] && (( $(budget_now) >= 24 )); then
            printf 'runid\n%s\n' "$id1"
          elif [[ $scenario == verify ]] && (( $(budget_now) >= 48 )); then
            printf 'runid\n%s\n' "$id0"
          fi ;;
        *) return 1 ;;
      esac
    }

    It "does not start a command with less than three seconds left"
      action_deadline=2
      When call sent_cli s-0.svc 26379 SENTINEL MASTERS
      The status should eq 3
      The stderr should include "action budget exhausted"
      The contents of file "$calls" should be blank
    End

    It "leaves only the remaining action budget for the second survivor"
      When call sentinel_member_leave
      The status should eq 1
      The stderr should include "action budget exhausted"
      The stderr should include "Failed to reconcile"
      The contents of file "$calls" should include "24 s-1.svc RESET"
      The contents of file "$calls" should include "45 s-1.svc SENTINELS"
      The value "$(budget_now)" should eq 49
    End

    It "does not restart the clock for final verification after two RESETs"
      scenario=verify
      When call sentinel_member_leave
      The status should eq 1
      The stderr should include "action budget exhausted"
      The stderr should include "did not converge"
      The value "$(grep -c RESET "$calls")" should eq 2
      The value "$(budget_now)" should eq 48
    End

    It "stops retrying an unreachable leaving Sentinel when another call cannot fit"
      scenario=unreachable
      action_budget=10
      When call sentinel_member_leave
      The status should eq 1
      The stderr should include "action budget exhausted"
      The value "$(grep -c MASTERS "$calls")" should eq 2
      The contents of file "$calls" should not include MYID
      The value "$(budget_now)" should eq 8
    End

    It "does not sleep beyond the deadline after a transport failure"
      scenario=unreachable
      action_budget=7
      When call sentinel_member_leave
      The status should eq 1
      The stderr should include "Failed to clear monitors"
      The value "$(budget_now)" should eq 7
      The value "$(grep -c MASTERS "$calls")" should eq 2
    End
  End

  Describe "monitor removal and survivor convergence"
    sent_cli() {
      printf '%s\n' "$*" >>"$calls"
      case "$1 $4" in
        "s-2.svc MASTERS")
          case "$scenario" in
            unreachable) return 1 ;;
            masters_denied) echo "NOPERM denied"; return 2 ;;
            malformed) printf 'flags\nmaster\n' ;;
            odd) printf 'name\nmain\nflags\n' ;;
            remaining) printf 'name\nmain\n' ;;
            first|remove_denied|bad_remove|unknown)
              if ! grep -q 'REMOVE' "$calls"; then
                printf 'name\nmain\nflags\nmaster\nname\nother\n'
              fi ;;
          esac ;;
        "s-2.svc REMOVE")
          case "$scenario" in
            remove_denied) echo "NOPERM denied"; return 2 ;;
            unknown) echo "ERR No such master with that name"; return 2 ;;
            bad_remove) echo QUEUED ;;
            *) echo OK ;;
          esac ;;
        "s-0.svc MYID") echo "$id0" ;;
        "s-1.svc MYID")
          case "$scenario" in
            dead) return 1 ;;
            bad_id) echo invalid ;;
            *) echo "$id1" ;;
          esac ;;
        "s-0.svc MASTERS") printf 'name\nmain\nname\nother\n' ;;
        "s-1.svc MASTERS")
          case "$scenario" in
            nonmonitor) return 0 ;;
            survivor_denied) return 2 ;;
            *) printf 'name\nmain\n' ;;
          esac ;;
        "s-0.svc SENTINELS")
          [[ $5 == main ]] || return 0
          case "$scenario" in
            first|bad_reset)
              case $(grep -c 's-0.svc .*SENTINELS main' "$calls") in
                1) printf 'runid\n%s\nrunid\n%s\n' "$id1" "$old"; return 0 ;;
                2) return 0 ;;
              esac ;;
            nonmonitor)
              if ! grep -q RESET "$calls"; then printf 'runid\n%s\n' "$id1"; fi
              return 0 ;;
            missing) return 0 ;;
            stale) printf 'runid\n%s\n' "$old"; return 0 ;;
            bad_known) printf 'name\nbogus\n'; return 0 ;;
            verify_error)
              if grep -q 's-1.svc .*SENTINELS' "$calls"; then return 2; fi ;;
          esac
          printf 'runid\n%s\n' "$id1" ;;
        "s-1.svc SENTINELS")
          if [[ $scenario == first && $(grep -c 's-0.svc .*SENTINELS main' "$calls") -lt 3 ]]; then
            return 2
          fi
          printf 'name\ns-0\nrunid\n%s\n' "$id0" ;;
        *" RESET")
          if [[ $scenario == bad_reset ]]; then echo OK; else echo 1; fi ;;
        *) return 2 ;;
      esac
    }

    Context "leaving sentinel errors"
      Parameters:value remove_denied masters_denied malformed odd bad_remove remaining
      It "fails before touching survivors on $1"
        scenario=$1
        When call sentinel_member_leave
        The status should eq 1
        The stderr should not be blank
        The contents of file "$calls" should not include "RESET"
        The contents of file "$calls" should not include "MYID"
      End
    End

    It "accepts an already removed master but checks all names"
      scenario=unknown
      When call sentinel_member_leave
      The status should be success
      The contents of file "$calls" should include "REMOVE other"
    End

    It "continues after three failed attempts to reach the leaving sentinel"
      scenario=unreachable
      When call sentinel_member_leave
      The status should be success
      The stderr should include "not reachable"
      The contents of file "$calls" should include "s-1.svc 26379 SENTINEL MYID"
      The value "$(grep -c 's-2.svc' "$calls")" should eq 3
    End

    It "resets only the stale monitor and waits for convergence before moving on"
      scenario=first
      When call sentinel_member_leave
      The status should be success
      The stdout should be blank
      The stderr should be blank
      The contents of file "$calls" should include "s-0.svc 26379 SENTINEL RESET main"
      The value "$(grep -c RESET "$calls")" should eq 1
      The value "$(grep -c 's-0.svc .*SENTINELS main' "$calls")" should eq 4
      The value "$(grep -c 's-2.svc .*MASTERS' "$calls")" should eq 2
      The value "$(budget_now)" should eq 2
    End

    It "removes the runid of a survivor which no longer monitors this master"
      scenario=nonmonitor
      When call sentinel_member_leave
      The status should be success
      The contents of file "$calls" should include "s-0.svc 26379 SENTINEL RESET main"
    End

    It "replays a clean view with no RESET or connection failure markers"
      When call sentinel_member_leave
      The status should be success
      The stdout should be blank
      The stderr should be blank
      The contents of file "$calls" should not include "RESET"
      The value "$(grep -c 's-1.svc 26379 SENTINEL SENTINELS main' "$calls")" should eq 2
    End

    Context "survivor errors"
      Parameters:value dead bad_id survivor_denied bad_known bad_reset stale verify_error
      It "fails closed on survivor error $1"
        scenario=$1
        When call sentinel_member_leave
        The status should eq 1
        The stderr should not be blank
      End
    End

    It "waits for a missing runid without resetting and fails if still absent"
      scenario=missing
      When call sentinel_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include "RESET"
    End
  End
End
