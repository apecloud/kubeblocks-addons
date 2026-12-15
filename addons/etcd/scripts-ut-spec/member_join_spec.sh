# shellcheck shell=bash
# ShellSpec and the included production script invoke the fixture functions indirectly.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "member_join_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

Describe 'Etcd memberJoin registration reconciliation'
  # setup_shellspec returns only from itself. Load the production functions
  # without changing ShellSpec's options or starting the action.
  ut_mode=true
  sed -n '/^check_join_member()/,/^# Shellspec magic/p' ../scripts/member-join.sh > "$SHELLSPEC_TMPBASE/member-join-functions.sh"
  Include "$SHELLSPEC_TMPBASE/member-join-functions.sh"
  unset ut_mode

  setup() {
    LEADER_POD_FQDN=etcd-0.headless
    KB_JOIN_MEMBER_POD_NAME=etcd-1
    KB_JOIN_MEMBER_POD_FQDN=etcd-1.headless
    PEER_ENDPOINT=''
    peer='http://etcd-1.headless:2380'
    scenario=absent
    add_count=0
    # The list command runs in a subshell, so record the call sequence on disk.
    calls="$SHELLSPEC_TMPBASE/member-join.calls"
    : > "$calls"
    get_endpoint_adapt_lb() { echo "$3"; }
    get_protocol() { echo http; }
    log() { echo "$1"; }
    error_exit() { echo "$1"; return 1; }
    exec_etcdctl() {
      echo "$3" >> "$calls"
      [ "$1" = 'etcd-0.headless:2379' ] || return 90
      shift
      case "$*" in
        'member list -w simple')
          if [ "$add_count" -gt 0 ]; then
            case "$scenario" in
              lost_reply) echo "2, unstarted, , $peer, , false"; return;;
              post_query_failure) return 1;;
              post_conflict) echo "2, started, wrong, $peer, , false"; return;;
            esac
          fi
          case "$scenario" in
            present) echo "2, started, etcd-1, $peer, http://etcd-1.headless:2379, false";;
            unstarted) echo "2, unstarted, , $peer, , false";;
            started_empty_name) echo "2, started, , $peer, http://etcd-1.headless:2379, false";;
            wrong_name) echo "2, started, other, $peer, http://other:2379, false";;
            wrong_peer) echo '2, started, etcd-1, http://wrong:2380, http://wrong:2379, false';;
            learner) echo "2, unstarted, , $peer, , true";;
            duplicate)
              echo "2, unstarted, , $peer, , false"
              echo "3, unstarted, , $peer, , false";;
            malformed) echo 'not membership';;
            empty_peer) echo '1, started, etcd-0, , http://etcd-0.headless:2379, false';;
            invalid_learner) echo '1, started, etcd-0, http://etcd-0.headless:2380, http://etcd-0.headless:2379, fals';;
            empty) :;;
            query_failure) return 1;;
            *) echo '1, started, etcd-0, http://etcd-0.headless:2380, http://etcd-0.headless:2379, false';;
          esac
          ;;
        "member add etcd-1 --peer-urls=$peer")
          add_count=$((add_count + 1))
          case "$scenario" in lost_reply|add_failure|post_query_failure|post_conflict) return 1;; esac
          ;;
        *) return 93;;
      esac
    }
  }
  BeforeEach setup

  It 'returns immediately after a successful add'
    When call add_member
    The status should be success
    The variable add_count should equal 1
    The contents of file "$calls" should equal $'list\nadd'
    The output should include 'Member etcd-1 joined cluster via leader etcd-0.headless'
  End

  Context "empty join inputs"
    Parameters
      KB_JOIN_MEMBER_POD_NAME
      LEADER_POD_FQDN
      KB_JOIN_MEMBER_POD_FQDN
    End
    It 'rejects an empty name or endpoint before querying membership'
      printf -v "$1" '%s' ''
      When call add_member
      The status should be failure
      The output should include 'Missing member name or endpoint'
      The contents of file "$calls" should equal ''
      The variable add_count should equal 0
    End
  End

  Context "already registered"
    Parameters
      present
      unstarted
    End
    It 'accepts an existing voter without adding it again'
      scenario="$1"
      When call add_member
      The status should be success
      The output should include 'already registered'
      The variable add_count should equal 0
    End

  End

  Context "invalid precondition"
    Parameters
      started_empty_name
      wrong_name
      wrong_peer
      learner
      duplicate
      malformed
      empty_peer
      invalid_learner
      empty
      query_failure
    End
    It 'fails closed before add on a conflict or unreadable membership'
      scenario="$1"
      When call add_member
      The status should be failure
      The output should include 'Cannot safely join member'
      The output should include 'Last observed membership'
      The variable add_count should equal 0
    End

  End

  It 'recovers when the add committed but its reply failed'
    scenario=lost_reply
    When call add_member
    The status should be success
    The variable add_count should equal 1
    The contents of file "$calls" should equal $'list\nadd\nlist'
    The output should include 'registration confirmed after add error'
  End

  Context "unconfirmed failure"
    Parameters
      add_failure
      post_query_failure
      post_conflict
    End
    It 'does not hide an unconfirmed add failure'
      scenario="$1"
      When call add_member
      The status should be failure
      The variable add_count should equal 1
      The contents of file "$calls" should equal $'list\nadd\nlist'
      The output should include 'registration could not be confirmed'
      The output should include 'Last observed membership'
    End
  End
  Context "failure diagnostics"
    Parameters
      wrong_name '2, started, other, http://etcd-1.headless:2380'
      add_failure '1, started, etcd-0, http://etcd-0.headless:2380'
      post_query_failure '(query failed)'
      empty '<(empty)>'
    End
    It 'includes the observed membership or an explicit failure marker'
      scenario="$1"
      When call add_member
      The status should be failure
      The output should include "$2"
    End
  End

  It 'bounds membership diagnostics to 20 lines'
    join_membership_snapshot=$(for i in {1..25}; do echo "member-line-$i"; done)
    join_membership_query_error=''
    When call log_join_membership
    The status should be success
    The output should include 'member-line-20'
    The output should not include 'member-line-21'
  End

  run_member_join_action() (
    # Mirror the pod paths under ShellSpec's temporary directory and execute
    # the command from the ComponentDefinition, including its log redirection.
    local pod_root="$SHELLSPEC_TMPBASE/member-join-pod" action
    mkdir -p "$pod_root/scripts" "$pod_root/tmp"
    sed 's|/scripts/|./scripts/|g' ../scripts/member-join.sh > "$pod_root/scripts/member-join.sh"
    chmod +x "$pod_root/scripts/member-join.sh"
    sed 's|/scripts/|./scripts/|g' ../scripts/common.sh > "$pod_root/scripts/common.sh"
    touch "$pod_root/scripts/kb-common.sh"
    action=$(sed -n 's|^ *- \(/scripts/member-join.sh .*\)$|\1|p' ../templates/cmpd.yaml |
      sed 's|/scripts/|./scripts/|g; s|/tmp/|./tmp/|g')
    export LEADER_POD_FQDN KB_JOIN_MEMBER_POD_NAME KB_JOIN_MEMBER_POD_FQDN PEER_ENDPOINT
    export CONFIG_FILE_PATH=/dev/null
    export scenario member_list
    etcdctl() {
      case "$*" in
        '--endpoints=http://etcd-0.headless:2379 member list -w simple')
          if [ "$scenario" = large_list ]; then
            printf '%s\n' "$member_list"
            return
          fi
          [ "$scenario" = lost_reply ] || return 1
          echo '1, started, etcd-0, http://etcd-0.headless:2380, http://etcd-0.headless:2379, false'
          if [ -f ./tmp/added ]; then
            echo '2, unstarted, , http://etcd-1.headless:2380, , false'
          fi
          ;;
        '--endpoints=http://etcd-0.headless:2379 member add etcd-1 --peer-urls=http://etcd-1.headless:2380')
          [ "$scenario" = lost_reply ] || return 1
          touch ./tmp/added
          return 1
          ;;
        *) return 1;;
      esac
    }
    export -f etcdctl
    cd "$pod_root" || return 1
    "$SHELLSPEC_SHELL" -c "$action"
  )

  large_membership() {
    local i
    # The marker starts at character 513. Only the final row matches the peer.
    printf '1, started, %0500dLONG_TAIL, http://row-1:2380, , false\n' 1
    for i in {2..24}; do
      echo "$i, started, row-$i, http://row-$i:2380, , false"
    done
    echo "25, started, $1, $peer, http://row-25:2379, false"
  }

  It 'logs only the bounded snapshot on conflict and resumes tracing'
    scenario=large_list
    member_list=$(large_membership wrong)
    expected=$(printf '%s\n' "$member_list" | head -n 20 | cut -c 1-512)
    action_log="$SHELLSPEC_TMPBASE/member-join-pod/tmp/member-join.log"
    When call run_member_join_action
    The status should be failure
    The contents of file "$action_log" should include "] Last observed membership: $expected"
    The contents of file "$action_log" should not include 'LONG_TAIL'
    The contents of file "$action_log" should not match pattern '*row-2[1-5]*'
    The contents of file "$action_log" should include '+ log_join_membership'
    The contents of file "$action_log" should include '+ error_exit'
  End

  It 'checks the last voter without tracing the list and resumes tracing on success'
    scenario=large_list
    member_list=$(large_membership etcd-1)
    action_log="$SHELLSPEC_TMPBASE/member-join-pod/tmp/member-join.log"
    When call run_member_join_action
    The status should be success
    The contents of file "$action_log" should include "+ log 'Member etcd-1 already registered"
    The contents of file "$action_log" should not include 'row-'
    The contents of file "$action_log" should not include 'LONG_TAIL'
  End

  It 'writes membership query failures to the log collected for memberJoin'
    scenario=query_failure
    When call run_member_join_action
    The status should be failure
    The contents of file "$SHELLSPEC_TMPBASE/member-join-pod/tmp/member-join.log" should include '] ERROR: Cannot safely join member'
  End

  It 'rechecks a lost add reply with errexit enabled in the action'
    scenario=lost_reply
    When call run_member_join_action
    The status should be success
    The contents of file "$SHELLSPEC_TMPBASE/member-join-pod/tmp/member-join.log" should include '] Member etcd-1 registration confirmed after add error'
  End
End
