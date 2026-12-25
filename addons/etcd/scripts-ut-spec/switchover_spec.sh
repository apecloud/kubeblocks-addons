# shellcheck shell=bash
# ShellSpec invokes the fixture functions by name.
# shellcheck disable=SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "switchover_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

Describe 'etcd switchover'
  prepare_scripts() {
    export pod_dir="$SHELLSPEC_TMPBASE/switchover"
    mkdir -p "$pod_dir/scripts"
    # Map the pod's script mount into the fixture and run the production entry point.
    for script in common.sh switchover.sh; do
      sed 's|/scripts/|./scripts/|g' "../scripts/$script" > "$pod_dir/scripts/$script"
    done
    touch "$pod_dir/scripts/kb-common.sh"
    echo 'advertise-client-urls: http://etcd-0.headless:2379' > "$pod_dir/config"
  }
  BeforeAll prepare_scripts

  setup() {
    export KB_SWITCHOVER_ROLE=leader COMPONENT_REPLICAS=3 PEER_ENDPOINT=''
    export KB_SWITCHOVER_CURRENT_FQDN=etcd-0.headless KB_SWITCHOVER_CANDIDATE_FQDN=etcd-1.headless
    export CONFIG_FILE_PATH="$pod_dir/config" calls="$pod_dir/calls" leader_file="$pod_dir/leader"
    export status_fail='' status_garbage='' move_status=0 move_keeps_leader='' fail_after_move='' status_zero=''
    unset candidate_member_id
    rm -f "$pod_dir/moved"
    echo etcd-0 > "$leader_file"
    : > "$calls"
  }
  BeforeEach setup

  # Members: etcd-0=1001(0x3e9), etcd-1=1002(0x3ea), etcd-2=1003(0x3eb).
  Mock etcdctl
    endpoint=${1#--endpoints=http://}
    pod=${endpoint%%.*}
    shift
    echo "$pod $*" >> "$calls"
    id_of() { case "$1" in etcd-0) echo 1001 ;; etcd-1) echo 1002 ;; etcd-2) echo 1003 ;; esac; }
    leader=$(cat "$leader_file")
    case "$*" in
      'endpoint status -w fields')
        [ -f "${leader_file%/*}/moved" ] && [ "$pod" = "$fail_after_move" ] && status_fail=$pod
        [ "$pod" = "$status_fail" ] && { echo "context deadline exceeded" >&2; exit 1; }
        [ "$pod" = "$status_garbage" ] && { echo 'garbage'; exit 0; }
        member_id=$(id_of "$pod") leader_id=$(id_of "$leader") errors='[]'
        [ "$pod" = etcd-1 ] && member_id=${candidate_member_id-$member_id}
        [ "$status_zero" = member ] && member_id=0
        [ "$status_zero" = leader ] && leader_id=0 errors='[etcdserver: no leader]'
        printf '"MemberID" : %s\n"Leader" : %s\n"IsLearner" : false\n"Errors" : %s\n' "$member_id" "$leader_id" "$errors" ;;
      'member list -w fields')
        printf '"ID" : %s\n' 1001 1002 1003 ;;
      move-leader*)
        [ "$move_status" = 0 ] || exit "$move_status"
        touch "${leader_file%/*}/moved"
        [ -n "$move_keeps_leader" ] && exit 0
        case "$2" in 3e9) echo etcd-0 ;; 3ea) echo etcd-1 ;; 3eb) echo etcd-2 ;; esac > "$leader_file" ;;
      *) echo "unexpected command: $*" >&2; exit 1 ;;
    esac
  End

  run_switchover() {
    cd "$pod_dir" || return 1
    "$SHELLSPEC_SHELL" scripts/switchover.sh
  }

  assert_candidate_calls() {
    awk '
      $2 == "endpoint" && $3 == "status" {
        if (!moves) before[$1] = 1
        else if ($1 == "etcd-2") verified = 1
      }
      $1 == "etcd-0" && $2 == "move-leader" && $3 == "3eb" { moves++ }
      END { exit !(NR <= 4 && moves == 1 && before["etcd-0"] && before["etcd-2"] && verified) }
    ' "$calls" || { cat "$calls" >&2; return 1; }
  }

  Context 'non-leader role'
    Parameters
      follower
      learner
      empty
    End
    It 'skips without contacting etcd'
      KB_SWITCHOVER_ROLE=${1%empty}
      When run run_switchover
      The status should be success
      The stderr should include 'Skipping'
      The contents of file "$calls" should eq ''
    End
  End

  It 'moves leadership to the first other member without a candidate'
    unset KB_SWITCHOVER_CANDIDATE_FQDN
    When run run_switchover
    The status should be success
    The stderr should include 'current node is no longer leader'
    The contents of file "$leader_file" should eq 'etcd-1'
    The contents of file "$calls" should include 'etcd-0 move-leader 3ea'
  End

  It 'moves leadership to the specified candidate and verifies it'
    KB_SWITCHOVER_CANDIDATE_FQDN=etcd-2.headless
    When run run_switchover
    The status should be success
    The stderr should include 'Switchover to candidate etcd-2.headless completed'
    The contents of file "$leader_file" should eq 'etcd-2'
    Assert assert_candidate_calls
  End

  It 'succeeds idempotently when the candidate is already leader'
    echo etcd-1 > "$leader_file"
    When run run_switchover
    The status should be success
    The stderr should include 'Leader has already changed to candidate'
    The contents of file "$calls" should not include 'move-leader'
  End

  It 'succeeds idempotently without a candidate when current is no longer leader'
    unset KB_SWITCHOVER_CANDIDATE_FQDN
    echo etcd-2 > "$leader_file"
    When run run_switchover
    The status should be success
    The stderr should include 'switchover already happened'
    The contents of file "$calls" should not include 'move-leader'
  End

  It 'fails when neither current nor candidate is leader'
    echo etcd-2 > "$leader_file"
    When run run_switchover
    The status should be failure
    The stderr should include 'is not leader either'
    The contents of file "$calls" should not include 'move-leader'
  End

  It 'fails when move-leader fails'
    move_status=1
    When run run_switchover
    The status should be failure
    The stderr should be present
    The contents of file "$leader_file" should eq 'etcd-0'
  End

  It 'fails when the candidate is not leader after move-leader'
    move_keeps_leader=1
    When run run_switchover
    The status should be failure
    The stderr should include 'Candidate is not leader after move-leader'
  End

  Context 'fail-closed when leadership cannot be read'
    It 'aborts without a candidate when current status is unreachable'
      unset KB_SWITCHOVER_CANDIDATE_FQDN
      status_fail=etcd-0
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to get endpoint status from etcd-0.headless:2379'
      The contents of file "$calls" should not include 'move-leader'
    End

    It 'aborts with a candidate when current status is unreachable'
      status_fail=etcd-0
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to get endpoint status from etcd-0.headless:2379'
      The contents of file "$calls" should not include 'move-leader'
    End

    It 'aborts when current status cannot be parsed'
      status_garbage=etcd-0
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to extract MemberID/Leader'
      The contents of file "$calls" should not include 'move-leader'
    End

    Context 'when etcd reports ID 0 without a candidate'
      Parameters
        leader
        member
      End
      It 'aborts instead of reporting that switchover already happened'
        unset KB_SWITCHOVER_CANDIDATE_FQDN
        status_zero=$1
        When run run_switchover
        The status should be failure
        The stderr should include 'Failed to extract MemberID/Leader (missing, or 0 when there is no leader)'
        The stderr should not include 'switchover already happened'
        The stderr should not include 'completed successfully'
        The contents of file "$calls" should not include 'move-leader'
      End
    End

    It 'aborts when current is not leader and the candidate is unreachable'
      echo etcd-2 > "$leader_file"
      status_fail=etcd-1
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to get endpoint status from etcd-1.headless:2379'
      The contents of file "$calls" should not include 'move-leader'
    End

    It 'aborts before move-leader when the candidate member ID cannot be read'
      status_fail=etcd-1
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to get endpoint status from etcd-1.headless:2379'
      The contents of file "$calls" should not include 'move-leader'
    End

    Context 'when the candidate reports an invalid MemberID'
      Parameters
        0     'Invalid MemberID from etcd-1.headless:2379'
        0000  'Invalid MemberID from etcd-1.headless:2379'
        empty 'Failed to extract MemberID from endpoint status'
      End
      It 'aborts before move-leader'
        export candidate_member_id="${1%empty}"
        When run run_switchover
        The status should be failure
        The stderr should include "ERROR: $2"
        The stderr should not include 'completed successfully'
        The contents of file "$calls" should include 'etcd-1 endpoint status'
        The contents of file "$calls" should not include 'move-leader'
      End
    End

    It 'does not report success when the candidate is unreachable after move-leader'
      fail_after_move=etcd-1
      When run run_switchover
      The status should be failure
      The stderr should include 'Failed to get endpoint status from etcd-1.headless:2379'
      The stderr should not include 'completed successfully'
    End
  End
End
