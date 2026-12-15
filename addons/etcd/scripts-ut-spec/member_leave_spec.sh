# shellcheck shell=bash
# ShellSpec invokes the fixture functions by name.
# shellcheck disable=SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "member_leave_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

Describe 'etcd member leave'
  prepare_scripts() {
    export pod_dir="$SHELLSPEC_TMPBASE/member-leave"
    mkdir -p "$pod_dir/scripts"
    # Map the pod's script mount into the fixture and run the production entry point.
    for script in common.sh member-leave.sh; do
      sed 's|/scripts/|./scripts/|g' "../scripts/$script" > "$pod_dir/scripts/$script"
    done
    sed '/^# Shellspec magic/,$d' "$pod_dir/scripts/member-leave.sh" > "$pod_dir/scripts/leave-functions.sh"
    touch "$pod_dir/scripts/kb-common.sh"
    echo 'initial-advertise-peer-urls: https://etcd-1.headless:2380' > "$pod_dir/config"
  }
  BeforeAll prepare_scripts

  setup() {
    export LEADER_POD_FQDN=etcd-0.headless KB_LEAVE_MEMBER_POD_NAME=etcd-1
    export KB_LEAVE_MEMBER_POD_FQDN=etcd-1.headless PEER_ENDPOINT=''
    export CONFIG_FILE_PATH="$pod_dir/config" calls="$pod_dir/calls"
    export before=present after=absent remove_status=0
    : > "$calls"
  }
  BeforeEach setup

  Mock etcdctl
    if [ "$1" != '--endpoints=http://etcd-0.headless:2379' ]; then
      echo "unexpected endpoint: $*" >> "$calls"
      exit 1
    fi
    shift
    case "$*" in
      'member list -w simple')
        state=$before
        if [ -s "$calls" ]; then state=$after; fi
        echo list >> "$calls"
        peer=https://etcd-1.headless:2380
        leader='1, started, etcd-0, https://etcd-0.headless:2380, http://etcd-0.headless:2379, false'
        member="fedcba9876543210, started, etcd-1, $peer, http://etcd-1.headless:2379, false"
        case "$state" in
          present) printf '%s\n' "$leader" "$member" ;;
          absent) echo "$leader" ;;
          unstarted) echo "fedcba9876543210, unstarted, , $peer, , false" ;;
          named_unstarted) echo "fedcba9876543210, unstarted, etcd-1, $peer, , false" ;;
          multi_peer) echo "fedcba9876543210, unstarted, , https://alt:2380,$peer, , true" ;;
          same_id) echo 'fedcba9876543210, started, other, https://other:2380, http://other:2379, false' ;;
          wrong_name) echo "2, started, other, $peer, http://other:2379, false" ;;
          wrong_peer) echo '2, started, etcd-1, https://other:2380, http://other:2379, false' ;;
          multiple) printf '%s\n' "$member" "2, unstarted, , $peer, , true" ;;
          conflict) printf '%s\n' "$member" '2, started, etcd-1, https://other:2380, http://other:2379, false' ;;
          malformed) printf '%s\n' "$member" 'not a member row' ;;
          bad_id) echo "xyz, unstarted, , $peer, , false" ;;
          zero_id) echo "0, unstarted, , $peer, , false" ;;
          bad_status) echo "2, unknown, , $peer, , false" ;;
          bad_name) echo "2, started, , $peer, , false" ;;
          empty) : ;;
          query_error) echo "$leader"; exit 1 ;;
        esac ;;
      'member remove fedcba9876543210')
        echo remove >> "$calls"
        exit "$remove_status" ;;
      *) echo "unexpected command: $*" >> "$calls"; exit 1 ;;
    esac
  End

  run_leave() {
    cd "$pod_dir" || return 1
    "$SHELLSPEC_SHELL" scripts/member-leave.sh
  }

  Context 'missing input or empty endpoint'
    Parameters
      KB_LEAVE_MEMBER_POD_NAME=
      LEADER_POD_FQDN=
      KB_LEAVE_MEMBER_POD_FQDN=
      PEER_ENDPOINT=etcd-0:
    End
    It 'fails before calling etcdctl'
      export "${1?}"
      When run run_leave
      The status should be failure
      The stderr should be present
      The contents of file "$calls" should eq ''
    End
  End

  It 'succeeds on replay when the target is already absent'
    before=absent
    When run run_leave
    The status should be success
    The stderr should be present
    The contents of file "$calls" should eq 'list'
  End

  Context 'successful removal'
    Parameters
      present
      unstarted
      named_unstarted
      multi_peer
    End
    It 'removes the matching ID without querying the leader again'
      before=$1
      When run run_leave
      The status should be success
      The stderr should be present
      The contents of file "$calls" should eq "$(printf '%s\n' list remove)"
    End
  End

  It 'succeeds when a failed remove is followed by confirmed absence'
    remove_status=1
    When run run_leave
    The status should be success
    The stderr should be present
    The contents of file "$calls" should eq "$(printf '%s\n' list remove list)"
  End

  Context 'untrustworthy initial membership'
    Parameters
      query_error
      empty
      malformed
      bad_id
      zero_id
      bad_status
      bad_name
      wrong_name
      wrong_peer
      multiple
    End
    It 'fails before issuing a remove'
      before=$1
      When run run_leave
      The status should be failure
      The stderr should be present
      The contents of file "$calls" should eq 'list'
    End
  End

  Context 'invalid row after a match'
    Parameters
      malformed
      multiple
      conflict
    End
    It 'fails without printing the matched ID'
      before=$1
      cd "$pod_dir" || return 1
      When run "$SHELLSPEC_SHELL" -c '. scripts/leave-functions.sh; get_leave_member_id etcd-0.headless https://etcd-1.headless:2380'
      The status should be failure
      The output should eq ''
      The stderr should be present
      The contents of file "$calls" should eq 'list'
    End
  End

  Context 'unconfirmed removal'
    Parameters
      present
      same_id
      query_error
      empty
      malformed
      wrong_peer
      multiple
    End
    It 'fails when the second list cannot confirm absence'
      after=$1 remove_status=1
      When run run_leave
      The status should be failure
      The stderr should be present
      The contents of file "$calls" should eq "$(printf '%s\n' list remove list)"
    End
  End
End
