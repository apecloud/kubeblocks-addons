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
    KB_LEAVE_MEMBER_POD_NAME="b-1"
    KB_LEAVE_MEMBER_POD_FQDN="b-1.svc"
    export ALL_SHARDS_POD_FQDN_LIST_A="b-1.other,isolated.svc,a-0.svc"
    CURRENT_SHARD_POD_FQDN_LIST=isolated.svc,b-1.svc
    SERVICE_PORT=6379
    REDIS_CLUSTER_ALL_SHARDS_HOST_NETWORK_PORT="a-0:7000,b-1:7001"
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
      "invalid.svc 6379 CLUSTER NODES")
        printf '%s\n' "$seed_row" "${peer_row/connected/bogus}" ;;
      "b-1.svc 7001 CLUSTER MYID")
        case "$scenario" in
          unreachable|forgotten*|late*) return 1 ;;
          myid_denied) echo "NOAUTH denied"; return 2 ;;
          myid_budget) return 3 ;;
          invalid_id) echo bogus ;;
          *) echo "$b" ;;
        esac ;;
      "b-1.svc 7001 CLUSTER NODES")
        case "$scenario" in
          unreachable|forgotten*|late*) return 1 ;;
          single|unknown) echo "$b 192.0.2.2:7001@17001 myself,master - 0 0 1 connected" ;;
          bad_single) echo "invalid" ;;
          other_became_owner)
            echo "${leaving_row/ slave / myself,slave }"
            if grep -q FORGET "$calls"; then echo "$dead_row 42"; fi ;;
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
        if [[ $scenario == verify_wrong_peer ]] && grep -q FORGET "$calls"; then
          echo "${dead_row/master,fail/myself,master}"
          return 0
        fi
        if [[ $1 == a-0.svc ]]; then
          case "$scenario" in
            seed_denied) return 2 ;;
            seed_budget) return 3 ;;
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
          if [[ $scenario == forgotten_late_name ]]; then
            echo "${peer_row/,c-0.svc/}"
          else
            echo "$peer_row"
          fi
        else
          case "$scenario" in
            peer_denied) return 2 ;;
            peer_budget) return 3 ;;
            missing_rc) exit 0 ;;
            wrong_peer) echo "$seed_row"; return 0 ;;
            malformed) echo "unexpected"; return 0 ;;
            minority|half) return 1 ;;
          esac
          if [[ $scenario == demoted ]]; then
            echo "${peer_row/ master / myself,slave }"
          else
            echo "${peer_row/ master / myself,master }"
          fi
          case "$scenario" in
            missing_master) ;;
            flagged) echo "${seed_row/myself,master/master,$flag}" ;;
            late_master) echo "${seed_row/myself,master/master,fail?}" ;;
            *) echo "${seed_row/myself,/}" ;;
          esac
          case "$scenario" in
            duplicate) echo "${seed_row/myself,/}" ;;
            short_row) echo "${dead_row% *}" ;;
            bad_link) echo "${dead_row/disconnected/unknown}" ;;
            upper_id) echo "${dead_row/$d/${d^^}}" ;;
          esac
        fi
        case "$scenario" in
          forgotten_down|forgotten_up) echo "$b 192.0.2.2:9001@19001 master - 0 0 3 connected 42" ;;
          forgotten_empty) echo "${dead_row/,d-0.svc/}" ;;
        esac
        if [[ $(grep -Fc "$*" "$calls") -gt 1 ]]; then
          case "$scenario" in
            verify_dead) return 1 ;;
            verify_bad) echo "truncated" ;;
            verify_two_self) echo "${dead_row/master,fail/myself,master}" ;;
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
          forgotten*|unknown|myid_only) return 0 ;;
          master_down) echo "${leaving_row/$a/$d}"; echo "$dead_row 8000" ;;
          multiple|other_became_owner)
            echo "$leaving_row"
            if [[ $1 != a-0.svc ]]; then echo "${leaving_row/$b/$d}"; fi ;;
          late_master)
            # Only the earlier seed linked this target to a.
            if [[ $1 != a-0.svc ]]; then echo "${leaving_row/slave $a/master -}"; fi ;;
          late*)
            if [[ $1 != a-0.svc ]]; then echo "$leaving_row"; fi ;;
          *) echo "$leaving_row" ;;
        esac ;;
      "192.0.2.2 9001 CLUSTER NODES")
        case "$scenario" in
          late_excluded)
            echo "$b 192.0.2.2:9001@19001 myself,slave $d 0 0 3 connected"
            echo "${seed_row/myself,master/master,fail}" ;;
          forgotten_down) return 1 ;;
          forgotten_up|late_self_owner) echo "$b 192.0.2.2:9001@19001 myself,master - 0 0 3 connected 42" ;;
          *) echo "$b 192.0.2.2:9001@19001 myself,slave $a 0 0 3 connected" ;;
        esac ;;
      "192.0.2.4 9004 CLUSTER NODES") return 1 ;;
      "b-1.svc 7001 ACL SAVE")
        if [[ $scenario == acl ]]; then return 2; fi
        if [[ $scenario == acl_budget ]]; then return 3; fi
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
        if [[ $scenario == reset_budget ]]; then return 3; fi
        echo OK ;;
      *) return 2 ;;
    esac
  }

  Context "node hostname"
    check_hostname() {
      local -A target_ids=() slot_owner_any=() named_ids=() row=()
      local leave_name=${2%%.*} seed_id=$a
      local view="$b $1 myself,slave $a 0 0 3 connected"
      parse_view_lines index "$b" "$view" || return 1
      [[ ${target_ids[$b]} == 1 ]] || return 1
      # Verify by name alone, without a known target ID.
      target_ids=()
      leave_name=$KB_LEAVE_MEMBER_POD_NAME
      if [[ -n $2 ]]; then
        ! parse_view_lines verify "$b" "$view"
      else
        parse_view_lines verify "$b" "$view"
      fi
    }

    Parameters
      "no comma" "192.0.2.2:9001@19001" ""
      "trailing comma" "192.0.2.2:9001@19001," ""
      "empty hostname" "192.0.2.2:9001@19001,,b-1.svc" ""
      "short hostname" "192.0.2.2:9001@19001,b-1,extra" "b-1"
      "FQDN" "2001:db8::3:9003@19003,b-1.svc,extra" "b-1.svc"
    End
    It "matches only the short name from the second comma-separated field ($1)"
      When call check_hostname "$2" "$3"
      The status should be success
    End
  End

  Context "invalid view"
    Parameters:value empty blank_line missing_self missing_role
    It "rejects $1 when parsing text"
      case "$1" in
        empty) view="" ;;
        blank_line) view="$seed_row"$'\n\n'"$peer_row" ;;
        missing_self) view="$peer_row" ;;
        missing_role) view=${seed_row/myself,master/myself} ;;
      esac
      When call parse_view_lines self "" "$view"
      The status should eq 1
    End
  End

  Context "migrating slots"
    parse_migration() (
      local pv_self_slots slot_dir
      slot_dir=$(mktemp -d) || return 1
      trap 'rm -rf "$slot_dir"' EXIT
      cd "$slot_dir" || return 1
      set +f
      shopt -s nullglob
      if [[ $1 == match ]]; then touch 1; fi
      parse_view_lines self "" "${seed_row% *} [1234->-$b]" || return 1
      [[ $- != *f* ]] || return 1
      printf '%s\n' "$pv_self_slots"
    )
    Parameters:value match no_match
    It "preserves the literal slot even with nullglob and $1"
      When call parse_migration "$1"
      The status should be success
      The output should eq "[1234->-$b]"
    End
  End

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
    ALL_SHARDS_POD_FQDN_LIST_A="b-1.other,isolated.svc"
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

  It "skips a malformed seed and tries the next candidate"
    ALL_SHARDS_POD_FQDN_LIST_A=invalid.svc,a-0.svc
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should include "invalid.svc 6379 CLUSTER NODES"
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
    Parameters:value owner local_owner late_owner late_self_owner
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

  Context "unreachable target without a matching hostname"
    Parameters:value forgotten_down forgotten_up
    It "rejects an unnamed slot owner regardless of endpoint reachability ($1)"
      scenario=$1
      seed_row="${seed_row% *} 0-41 43-8191"
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "Cannot rule out b-1 as unnamed slot owner $b"
      The contents of file "$calls" should include "192.0.2.2 9001 CLUSTER NODES"
      The contents of file "$calls" should not include "ACL SAVE"
      The contents of file "$calls" should not include FORGET
      The contents of file "$calls" should not include RESET
    End
  End

  Context "already forgotten target"
    Parameters:value forgotten forgotten_late_name forgotten_empty
    It "verifies a replay when every slot owner is named in at least one view ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should be success
      The stderr should include "not reachable"
      The contents of file "$calls" should not include FORGET
      The value "$(grep -c 'a-0.svc 7000 CLUSTER NODES' "$calls")" should eq 2
    End
  End

  It "accepts Unknown node when replaying after a partial leave"
    scenario=unknown
    When call cluster_member_leave
    The status should be success
    The contents of file "$calls" should include "CLUSTER FORGET $b"
    The contents of file "$calls" should include "CLUSTER RESET SOFT"
  End

  Context "parallel peer discovery"
    setup_peers() {
      ALL_SHARDS_POD_FQDN_LIST_A="a-0.svc"
      probe_root=$(mktemp -d) || return 1
      TMPDIR=$probe_root
      peers=17
    }
    BeforeEach 'setup_peers'
    AfterEach 'rm -rf "$probe_root"'

    falkordb_cluster_cli() {
      local i
      printf '%s\n' "$*" >>"$calls"
      case "$*" in
        "a-0.svc 7000 CLUSTER NODES")
          echo "$seed_row"
          if grep -q FORGET "$calls"; then return 0; fi
          echo "$leaving_row"
          for ((i=1; i<=peers; i++)); do
            printf '%040x master-%d:6379 master - 0 0 1 connected %d\n' "$i" "$i" "$((8191+i))"
            if [[ $scenario == seven ]]; then
              printf '%040x replica-%d:6379 slave %040x 0 0 1 connected\n' "$((100+i))" "$i" "$i"
            fi
          done ;;
        "b-1.svc 7001 CLUSTER MYID") echo "$b" ;;
        "b-1.svc 7001 CLUSTER NODES") echo "${leaving_row/ slave / myself,slave }" ;;
        master-*" CLUSTER NODES")
          i=${1#master-}
          printf '%040x master-%d:6379 myself,master - 0 0 1 connected %d\n' "$i" "$i" "$((8191+i))"
          echo "${seed_row/myself,/}"
          echo "done $i" >>"$calls" ;;
        replica-*" CLUSTER NODES") sleep 1; return 1 ;;
        *" CLUSTER FORGET "*|*" CLUSTER RESET SOFT"|*" ACL SAVE") echo OK ;;
        *) return 2 ;;
      esac
    }

    It "forgets on all seven masters in under four seconds despite six one-second replica timeouts"
      scenario=seven
      peers=6
      cli_timeout=1
      start=$SECONDS
      When call cluster_member_leave
      The status should be success
      The stderr should include "not reachable"
      The value "$((SECONDS - start < 4))" should eq 1
      The value "$(grep -c '^replica-.* CLUSTER NODES' "$calls")" should eq 6
      The value "$(grep "CLUSTER FORGET $b" "$calls" | sort -u | grep -c '^master-')" should eq 6
      The contents of file "$calls" should include "a-0.svc 7000 CLUSTER FORGET $b"
      The value "$(ls -A "$TMPDIR")" should be blank
    End

    It "waits for the first 16 before probing and aggregating the last peer"
      When call cluster_member_leave
      The status should be success
      The value "$(awk '/^master-17 / {exit} /^done / {n++} END {print n}' "$calls")" should eq 16
      The value "$(grep -c "CLUSTER FORGET $b" "$calls")" should eq 18
      The value "$(grep -c '^master-17 6379 CLUSTER NODES' "$calls")" should eq 2
      The value "$(ls -A "$TMPDIR")" should be blank
    End

    It "reuses the seed alone without leaking a trap or probe directory"
      peers=0
      previous_trap=$(trap -p EXIT)
      When call cluster_member_leave
      The status should be success
      The value "$(grep -c "CLUSTER FORGET $b" "$calls")" should eq 1
      The value "$(trap -p EXIT)" should eq "$previous_trap"
      The value "$(ls -A "$TMPDIR")" should be blank
    End

    It "does not start another batch or FORGET when only two seconds remain"
      budget_now() {
        if grep -q '^done ' "$calls"; then echo 48; else echo 0; fi
      }
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "action budget exhausted"
      The value "$(grep -c '^done ' "$calls")" should eq 16
      The contents of file "$calls" should not include "master-17"
      The contents of file "$calls" should not include FORGET
      The value "$(ls -A "$TMPDIR")" should be blank
    End
  End

  Context "direct master"
    It "uses the earlier slave row when a later view identifies the target and marks its master fail?"
      scenario=late_master
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "master $a unhealthy in view of $c"
      The contents of file "$calls" should not include FORGET
    End

    It "ignores both master claims and health flags from a peer later identified as leaving"
      scenario=late_excluded
      When call cluster_member_leave
      The status should be success
      The stderr should include "not reachable"
      The contents of file "$calls" should include "192.0.2.2 9001 CLUSTER NODES"
      The contents of file "$calls" should not include "192.0.2.2 9001 CLUSTER FORGET"
      The value "$(grep -c "CLUSTER FORGET $b" "$calls")" should eq 2
    End

    It "rejects an unreachable master even with two of three slot owners reachable"
      scenario=master_down
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "master $d"
      The contents of file "$calls" should not include "ACL SAVE"
      The contents of file "$calls" should not include FORGET
    End

    Context "health flags"
      Parameters:value fail 'fail?' handshake noaddr
      It "rejects a direct master marked $1 by another peer"
        scenario=flagged
        flag=$1
        When call cluster_member_leave
        The status should eq 1
        The stderr should include "master $a"
        The contents of file "$calls" should not include "ACL SAVE"
        The contents of file "$calls" should not include FORGET
      End
    End

    It "requires every survivor to see the direct master"
      scenario=missing_master
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "master $a"
      The contents of file "$calls" should not include FORGET
    End

    It "requires the direct master to report itself as master"
      scenario=demoted
      leaving_row=${leaving_row/$a/$c}
      When call cluster_member_leave
      The status should eq 1
      The stderr should include "master $c"
      The contents of file "$calls" should not include FORGET
    End

    It "accepts a healthy direct master without slots"
      seed_row=${seed_row% *}
      When call cluster_member_leave
      The status should be success
      The value "$(grep -c FORGET "$calls")" should eq 2
    End

    It "ignores the leaving replica's own master field when peers already forgot it"
      scenario=myid_only
      leaving_row=${leaving_row/$a/$d}
      When call cluster_member_leave
      The status should be success
      The value "$(grep -c FORGET "$calls")" should eq 2
    End
  End

  Context "invalid discovery"
    Parameters:value seed_denied myid_denied invalid_id peer_denied malformed wrong_peer missing_rc duplicate short_row bad_link upper_id
    It "rejects errors before changing any peers ($1)"
      scenario=$1
      When call cluster_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include FORGET
    End
  End

  Context "budget exhaustion"
    Parameters:value seed_budget myid_budget peer_budget acl_budget
    It "stops before FORGET on rc=3 at $1"
      scenario=$1
      peer_row=${peer_row% *}
      When call cluster_member_leave
      The status should eq 1
      The stderr should not be blank
      The contents of file "$calls" should not include FORGET
    End
  End

  Context "failed removal"
    Parameters:value forbidden bad_reply forget_dead verify_dead verify_bad residual_id residual_name verify_two_self verify_wrong_peer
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

  It "checks every target for slot ownership in the fresh local view before RESET"
    scenario=other_became_owner
    When call cluster_member_leave
    The status should eq 1
    The stderr should include "Node $d still owns slots"
    The contents of file "$calls" should include "CLUSTER FORGET $d"
    The contents of file "$calls" should not include RESET
  End

  Context "local cleanup"
    Parameters:value acl reset reset_budget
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
