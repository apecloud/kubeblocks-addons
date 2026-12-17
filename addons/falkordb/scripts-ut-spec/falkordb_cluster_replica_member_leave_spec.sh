# shellcheck shell=bash
# shellcheck disable=SC2034

validate_shell_type_and_version bash 4 &>/dev/null || exit 0
source ./utils.sh
common_library_file=$(mktemp)
generate_common_library "$common_library_file"

Describe "FalkorDB Cluster memberLeave"
  Include "$common_library_file"
  Include ../falkordb-cluster-scripts/falkordb-cluster-common.sh
  Include ../falkordb-cluster-scripts/falkordb-cluster-replica-member-leave.sh
  AfterAll 'rm -f "$common_library_file"'

  setup() {
    ut_mode=true
    calls=$(mktemp)
    KB_LEAVE_MEMBER_POD_NAME=b-1
    KB_LEAVE_MEMBER_POD_FQDN=b-1.svc
    export ALL_SHARDS_POD_FQDN_LIST_A=b-1.other,isolated.svc,a-0.svc
    CURRENT_SHARD_POD_FQDN_LIST=isolated.svc,b-1.svc
    SERVICE_PORT=6379
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT=a-0:7000,b-1:7001
    a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    c=cccccccccccccccccccccccccccccccccccccccc
    d=dddddddddddddddddddddddddddddddddddddddd
    seed_row="$a 192.0.2.1:9000@19000,a-0.svc myself,master - 0 0 1 connected 0-8191"
    peer_row="$c 2001:db8::3:9003@19003,c-0.svc master - 0 0 2 connected 8192-16383"
    leaving_row="$b 192.0.2.2:9001@19001,b-1.svc slave $a 0 0 3 connected"
    dead_row="$d 192.0.2.4:9004@19004,d-0.svc master,fail - 0 0 4 disconnected"
    scenario=normal
  }
  BeforeEach 'setup'
  AfterEach 'rm -f "$calls"'

  # Every endpoint has its own view. Re-reads after FORGET only contain survivors.
  falkordb_cluster_cli() {
    printf '%s\n' "$*" >>"$calls"
    case "$*" in
      "isolated.svc 6379 CLUSTER NODES") echo "${dead_row/master,fail/myself,master}" ;;
      "failed.svc 6379 CLUSTER NODES")
        printf '%s\n' "${dead_row/master,fail/myself,master,fail}" "$peer_row" ;;
      "b-1.svc 7001 CLUSTER MYID")
        case "$scenario" in
          unreachable|forgotten|late|late_owner) return 1 ;;
          myid_denied) echo "NOAUTH denied"; return 2 ;;
          invalid_id) echo bogus ;;
          *) echo "$b" ;;
        esac ;;
      "b-1.svc 7001 CLUSTER NODES")
        case "$scenario" in
          unreachable|forgotten|late|late_owner) return 1 ;;
          single|unknown) echo "$b 192.0.2.2:7001@17001 myself,master - 0 0 1 connected" ;;
          bad_single) echo "invalid" ;;
          became_owner)
            if grep -q FORGET "$calls"; then
              echo "$b 192.0.2.2:7001@17001 myself,master - 0 0 1 connected 42"
            else
              echo "${leaving_row/ slave / myself,slave }"
            fi ;;
          local_owner) echo "$b 192.0.2.2:7001@17001 myself,master - 0 0 1 connected 42" ;;
          *) printf '%s\n' "${leaving_row/ slave / myself,slave }" "${seed_row/myself,/}" ;;
        esac ;;
      "a-0.svc 7000 CLUSTER NODES"|"2001:db8::3 9003 CLUSTER NODES")
        if [[ $1 == a-0.svc ]]; then
          case "$scenario" in
            seed_denied) return 2 ;;
            single|multi|bad_single) return 1 ;;
          esac
          echo "$seed_row"
          if [[ $scenario == late* ]] && ! grep -q FORGET "$calls"; then
            if [[ $scenario == late_owner ]]; then
              echo "$b 192.0.2.2:9001@19001 master - 0 0 3 connected 12"
            else
              echo "${leaving_row/,b-1.svc/}"
            fi
          fi
          echo "$peer_row"
        else
          case "$scenario" in
            peer_denied) return 2 ;;
            malformed) echo "unexpected"; return 0 ;;
            minority|half) return 1 ;;
          esac
          printf '%s\n' "${peer_row/ master / myself,master }" "${seed_row/myself,/}"
        fi
        if [[ $(grep -Fc "$*" "$calls") -gt 1 ]]; then
          case "$scenario" in
            verify_dead) return 1 ;;
            verify_bad) echo "truncated" ;;
            residual_id) echo "${leaving_row/,b-1.svc/}" ;;
            residual_name) echo "${leaving_row/$b/$d}" ;;
          esac
          return 0
        fi
        case "$scenario" in
          owner) echo "$b 192.0.2.2:9001@19001,b-1.svc master - 0 0 3 connected [7->-$a]" ;;
          dead) echo "$leaving_row"; echo "${dead_row/master,fail/slave,fail}" ;;
          minority|majority) echo "$leaving_row"; echo "${dead_row/fail/fail?} 8000" ;;
          no_slots) echo "$leaving_row"; echo "$dead_row" ;;
          forgotten|unknown) return 0 ;;
          multiple)
            echo "$leaving_row"
            if [[ $1 != a-0.svc ]]; then echo "${leaving_row/$b/$d}"; fi ;;
          late|late_owner)
            if [[ $1 != a-0.svc ]]; then echo "$leaving_row"; fi ;;
          *) echo "$leaving_row" ;;
        esac ;;
      "192.0.2.2 9001 CLUSTER NODES") echo "$b 192.0.2.2:9001@19001 myself,slave $a 0 0 3 connected" ;;
      "192.0.2.4 9004 CLUSTER NODES") return 1 ;;
      "b-1.svc 7001 ACL SAVE")
        if [[ $scenario == acl ]]; then return 2; fi
        echo OK ;;
      *" CLUSTER FORGET "*)
        case "$scenario" in
          unknown) echo "ERR Unknown node $b"; return 2 ;;
          forbidden) echo "ERR Can't forget my master"; return 2 ;;
          forget_dead) return 1 ;;
          bad_reply) echo QUEUED ;;
          *) echo OK ;;
        esac ;;
      "b-1.svc 7001 CLUSTER RESET SOFT")
        if [[ $scenario == reset ]]; then return 1; fi
        echo OK ;;
      *) return 2 ;;
    esac
  }

  Context "environment"
    Parameters:value KB_LEAVE_MEMBER_POD_NAME KB_LEAVE_MEMBER_POD_FQDN
    It "rejects missing $1 before connecting"
      unset "$1"
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "$1"
      The contents of file "$calls" should be blank
    End
  End

  It "skips the leaving and isolated pods, reuses the seed FQDN and contacts peers by announced IP and port"
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should not include "b-1.other"
    The contents of file "$calls" should not include "192.0.2.1"
    The contents of file "$calls" should include "isolated.svc 6379 CLUSTER NODES"
    The contents of file "$calls" should include "a-0.svc 7000 CLUSTER FORGET $b"
    The contents of file "$calls" should include "2001:db8::3 9003 CLUSTER FORGET $b"
    The contents of file "$calls" should include "b-1.svc 7001 ACL SAVE"
    The contents of file "$calls" should include "b-1.svc 7001 CLUSTER RESET SOFT"
    The value "$(grep -c '2001:db8::3 9003 CLUSTER NODES' "$calls")" should eq 2
  End

  It "also finds seeds in the current shard list"
    ALL_SHARDS_POD_FQDN_LIST_A=b-1.other,isolated.svc
    CURRENT_SHARD_POD_FQDN_LIST=isolated.svc,a-0.svc
    When call cluster_member_leave
    The status should be success
    The value "$(grep -c 'isolated.svc' "$calls")" should eq 1
    The contents of file "$calls" should include "a-0.svc 7000 CLUSTER FORGET $b"
  End

  It "skips a failed seed even when it has a multi-node view"
    ALL_SHARDS_POD_FQDN_LIST_A=failed.svc,a-0.svc
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should include "failed.svc 6379 CLUSTER NODES"
    The contents of file "$calls" should include "a-0.svc 7000 CLUSTER FORGET $b"
  End

  It "forgets all IDs for the leaving hostname on every reachable peer"
    scenario=multiple
    When call cluster_member_leave
    The status should be success
    The value "$(grep -c "CLUSTER FORGET $b" "$calls")" should eq 2
    The value "$(grep -c "CLUSTER FORGET $d" "$calls")" should eq 2
  End

  Context "slot ownership"
    Parameters:value owner local_owner late_owner
    It "blocks slot owners including migrating slots and IDs discovered later ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "switchover"
      The contents of file "$calls" should not include FORGET
      The contents of file "$calls" should not include RESET
    End
  End

  Context "unreachable peers"
    Parameters:value dead no_slots majority
    It "forgets on reachable peers only when a strict majority is reachable ($1)"
      scenario=$1
      if [[ $scenario == no_slots ]]; then peer_row=${peer_row% *}; fi
      When call cluster_member_leave
      The status should be success
      The stderr should include "not reachable"
      The contents of file "$calls" should not include "192.0.2.4 9004 CLUSTER FORGET"
      The value "$(grep -c FORGET "$calls")" should eq 2
    End
  End

  Context "insufficient quorum"
    Parameters:value minority half
    It "counts failed slot owners in the denominator and refuses $1"
      scenario=$1
      peer_row=${peer_row/ master / master,fail? }
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "majority"
      The contents of file "$calls" should not include FORGET
    End
  End

  It "requires at least one non-target slot owner"
    seed_row=${seed_row% *}
    peer_row=${peer_row% *}
    When call cluster_member_leave
    The status should eq 1
    The stderr should include "majority"
    The contents of file "$calls" should not include FORGET
  End

  Context "unreachable target"
    Parameters:value unreachable late
    It "finds an unreachable target by hostname and excludes it from peer operations ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should be success
      The stderr should include "not reachable"
      The contents of file "$calls" should include "a-0.svc 7000 CLUSTER FORGET $b"
      The contents of file "$calls" should not include "192.0.2.2 9001 CLUSTER FORGET"
      The contents of file "$calls" should not include RESET
    End
  End

  It "verifies even when all peers forgot an unreachable target"
    scenario=forgotten
    When call cluster_member_leave
    The status should be success
    The stderr should include "not reachable"
    The contents of file "$calls" should not include FORGET
    The value "$(grep -c 'a-0.svc 7000 CLUSTER NODES' "$calls")" should eq 2
  End

  It "accepts Unknown node when replaying after a partial leave"
    scenario=unknown
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should include "CLUSTER FORGET $b"
    The contents of file "$calls" should include "CLUSTER RESET SOFT"
  End

  Context "invalid discovery"
    Parameters:value seed_denied myid_denied invalid_id peer_denied malformed
    It "rejects errors before changing any peers ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include FORGET
    End
  End

  Context "failed removal"
    Parameters:value forbidden bad_reply forget_dead verify_dead verify_bad residual_id residual_name
    It "does not reset after a failed FORGET or verification ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should include FORGET
      The contents of file "$calls" should not include RESET
    End
  End

  It "does not reset or confirm removal if the leaving node acquired slots during the operation"
    scenario=became_owner
    When call cluster_member_leave
    The status should eq 1
    The stderr should include "switchover"
    The contents of file "$calls" should not include RESET
  End

  Context "local cleanup"
    Parameters:value acl reset
    It "treats $1 as best effort"
      scenario=$1
      When call cluster_member_leave
      The status should be success
      The stderr should not be blank
      The contents of file "$calls" should include "CLUSTER FORGET $b"
      The contents of file "$calls" should include "CLUSTER RESET SOFT"
    End
  End

  It "accepts a valid isolated leaving node when no seed exists"
    scenario=single
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should not include FORGET
  End

  Context "no seed"
    Parameters:value multi bad_single
    It "rejects an unproven leave without a seed ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include FORGET
    End
  End
End
