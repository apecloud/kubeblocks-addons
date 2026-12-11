# shellcheck shell=bash
# ShellSpec invokes the fixture functions by name.
# shellcheck disable=SC2329

Describe 'etcd member leave'
  prepare_scripts() {
    export pod_dir="$SHELLSPEC_TMPBASE/member-leave"
    mkdir -p "$pod_dir/scripts"
    # Map the pod's script mount into the fixture and run the production entry point.
    for script in common.sh member-leave.sh; do
      sed 's|/scripts/|./scripts/|g' "../scripts/$script" > "$pod_dir/scripts/$script"
    done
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
    if [ "$1 $2 $3" != '--endpoints=http://etcd-0.headless:2379 --dial-timeout=3s --command-timeout=5s' ]; then
      echo "unexpected endpoint or timeout: $*" >> "$calls"
      exit 1
    fi
    shift 3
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
          multi_peer) echo "fedcba9876543210, unstarted, , https://alt:2380,$peer, , true" ;;
          same_id) echo 'fedcba9876543210, started, other, https://other:2380, http://other:2379, false' ;;
          wrong_name) echo "2, started, other, $peer, http://other:2379, false" ;;
          wrong_peer) echo '2, started, etcd-1, https://other:2380, http://other:2379, false' ;;
          multiple) printf '%s\n' "$member" "2, unstarted, , $peer, , true" ;;
          duplicate_id) printf '%s\n' "$member" "fedcba9876543210, unstarted, , https://other:2380, , false" ;;
          malformed) printf '%s\n' "$member" 'not a member row' ;;
          bad_peer) echo '2, unstarted, , invalid, , false' ;;
          bad_id) echo "xyz, unstarted, , $peer, , false" ;;
          bad_status) echo "2, unknown, , $peer, , false" ;;
          bad_name) echo "2, started, , $peer, , false" ;;
          bad_learner) echo "2, unstarted, , $peer, , unknown" ;;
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

  It 'succeeds on replay when the target is already absent'
    before=absent
    When run run_leave
    The status should be success
    The stderr should be present
    The contents of file "$calls" should eq 'list'
  End

  Context 'confirmed removal'
    Parameters
      present 0
      unstarted 0
      multi_peer 0
      present 1
    End
    It 'confirms absence after removing the matching ID'
      before=$1 remove_status=$2
      When run run_leave
      The status should be success
      The stderr should be present
      The contents of file "$calls" should eq "$(printf '%s\n' list remove list)"
    End
  End

  Context 'untrustworthy initial membership'
    Parameters
      query_error
      empty
      malformed
      bad_peer
      bad_id
      bad_status
      bad_name
      bad_learner
      wrong_name
      wrong_peer
      multiple
      duplicate_id
    End
    It 'fails before issuing a remove'
      before=$1
      When run run_leave
      The status should be failure
      The stderr should be present
      The contents of file "$calls" should eq 'list'
    End
  End

  Context 'unconfirmed removal'
    Parameters
      present 0
      present 1
      same_id 0
      query_error 0
      query_error 1
      empty 0
      malformed 0
      wrong_peer 0
      multiple 0
    End
    It 'fails when the second list cannot confirm absence'
      after=$1 remove_status=$2
      When run run_leave
      The status should be failure
      The stderr should be present
      The contents of file "$calls" should eq "$(printf '%s\n' list remove list)"
    End
  End
End
