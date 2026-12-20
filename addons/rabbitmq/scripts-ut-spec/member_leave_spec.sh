# shellcheck shell=bash
# The script reads the environment and the selected view through Include.
# shellcheck disable=SC2034

Describe 'RabbitMQ memberLeave'
  Include ../scripts/member_leave.sh

  p0=rabbit@demo-rabbitmq-0.demo-rabbitmq-headless.test
  p1=rabbit@demo-rabbitmq-1.demo-rabbitmq-headless.test
  p2=rabbit@demo-rabbitmq-2.demo-rabbitmq-headless.test
  survivors="$p0
$p1"
  members="$survivors
$p2"
  RABBITMQ_NODENAME=$p0
  KB_LEAVE_MEMBER_POD_NAME=demo-rabbitmq-2

  table() {
    printf 'Disk Nodes\n\n%s\n\nRunning Nodes\n\n%s\n\nVersions\n\nNetwork Partitions\n\n(none)\n' "$1" "$2"
  }

  # ML09 captures, with only the cluster and namespace replaced. Pod 2's
  # final stdout is empty. Its error and exit code come from the .stderr file.
  check_capture() {
    local disk running
    disk=$(cluster_status_section_nodes 'Disk Nodes' < "$1") || return 1
    running=$(cluster_status_section_nodes 'Running Nodes' < "$1") || return 1
    [[ $disk == "$members" && $running == "$2" ]] && partitions_ok < "$1"
  }

  check_version() {
    check_capture "cluster_status_${1}_baseline_0.txt" "$members" &&
      check_capture "cluster_status_${1}_precondition_0.txt" "$survivors" &&
      check_capture "cluster_status_${1}_final_0.txt" "$survivors" &&
      check_capture "cluster_status_${1}_final_1.txt" "$survivors"
  }

  Context 'ML09 tables'
    Parameters
      "3.8.34"
      "4.1.8"
      "4.2.1"
      "4.3.1"
    End
    It "checks Disk Nodes, Running Nodes and Network Partitions for RabbitMQ $1"
      When call check_version "$1"
      The status should be success
    End
  End

  It 'rejects EOF inside Disk Nodes even after reading valid nodes'
    read_disk() {
      cluster_status_section_nodes 'Disk Nodes' < cluster_status_truncated.txt >/dev/null
    }
    When call read_disk
    The status should eq 1
  End

  It 'rejects a partition under a bold heading with trailing whitespace'
    bold_partition() {
      partitions_ok <<< $'\033[1mNetwork Partitions\033[0m  \r\n\r\nrabbit@a cannot reach rabbit@b'
    }
    When call bold_partition
    The status should eq 1
  End

  It 'rejects a missing Network Partitions heading'
    Data
      #|Alarms
      #|
      #|(none)
    End
    When call partitions_ok
    The status should eq 1
  End

  It 'rejects an empty Network Partitions section at EOF'
    Data
      #|Network Partitions
      #|
    End
    When call partitions_ok
    The status should eq 1
  End

  It 'classifies a lone running member as NoPeer'
    L=$p2
    DISK=$members
    RUNNING=$p2
    When call classify
    The output should eq NoPeer
  End

  acquire_lock() { return "${lock_rc:-0}"; }

  Describe 'lock descriptor'
    DEADLINE=$((SECONDS + 25))
    Mock timeout
      [[ ! -e /dev/fd/9 ]] && echo closed
    End

    with_lock() {
      # Use flock(2) directly so this also runs on macOS without the flock CLI.
      python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' || return 1
      rmq_ctl 8 cluster_status && [[ -e /dev/fd/9 ]]
    }

    It 'keeps the lock in the parent but closes FD 9 in the child'
      run_locked() { with_lock 9>"$SHELLSPEC_TMPBASE/member_leave.lock"; }
      When call run_locked
      The status should be success
      The output should eq closed
    End

    It 'runs the command when FD 9 is already closed'
      run_unlocked() { rmq_ctl 8 cluster_status 9>&-; }
      When call run_unlocked
      The status should be success
      The output should eq closed
    End
  End

  Describe 'command budget'
    timeout() { echo "$*" >&2; return 99; }
    rabbitmqctl() { echo "unexpected rabbitmqctl" >&2; return 99; }

    It 'does not launch even the first command if the budget is exhausted'
      LEAVE_BUDGET=0
      When call main
      The status should eq 1
      The output should include Unknown
      The stderr should be blank
    End

    It 'limits a command to the remaining time'
      # Freeze the clock so crossing a wall-clock second cannot change the test.
      unset SECONDS
      SECONDS=0
      DEADLINE=3
      When call rmq_ctl 8 -n "$p2" stop_app
      The stderr should eq "3 rabbitmqctl -n $p2 stop_app"
      The status should eq 99
    End
  End

  Describe 'replay and safety checks'
    healthy=$(<cluster_status_3.8.34_baseline_0.txt)
    stopped=$(<cluster_status_3.8.34_precondition_0.txt)
    truncated=$(<cluster_status_truncated.txt)
    # Line 21 is p2 in Running Nodes. Also simulate a view with p2 gone from Disk.
    truncated_running=$(head -n 20 cluster_status_4.3.1_baseline_0.txt)
    truncated_removed=${truncated_running/"$p2"/}
    removed=$(table "$survivors" "$survivors")
    local_view=$healthy
    peer_view=$healthy
    after_stop=$stopped
    after_forget=$removed
    query='cluster_status --formatter table'

    # Trace even calls in command substitutions. Only actions change the
    # simulated peer's view, independently of the action's return code.
    rmq_ctl() {
      echo "$*" >&2
      if [[ $2 == cluster_status ]]; then
        if [[ -n ${local_error:-} ]]; then
          cat "$local_error" >&2
          return 64
        fi
        echo "$local_view"
        return "${local_rc:-0}"
      fi
      case "$4" in
        cluster_status)
          if [[ $1 == 5 && $3 == "$p0" && -n ${probe0:-} ]]; then
            echo "$probe0"
          else
            echo "$peer_view"
          fi
          return "${peer_rc:-0}"
          ;;
        stop_app)
          peer_view=$after_stop
          return "${stop_rc:-0}"
          ;;
        forget_cluster_node)
          peer_view=$after_forget
          peer_rc=${recheck_rc:-0}
          if [[ -n ${forget_error:-} ]]; then
            echo "$forget_error" >&2
            return 2
          fi
          ;;
        *) return 99 ;;
      esac
    }

    It 'queries a live peer from a healthy leaving node and verifies both actions on that peer'
      RABBITMQ_NODENAME=$p2
      When call main
      The status should be success
      The stderr should eq "8 $query
5 -n $p0 $query
8 -n $p2 stop_app
8 -n $p0 $query
10 -n $p0 forget_cluster_node $p2
8 -n $p0 $query"
      The output should include "memberLeave L=$p2 Q=$p0 stop_app"
      The output should include "memberLeave L=$p2 Q=$p0 forget_cluster_node"
    End

    Context 'stopped local application'
      Parameters
        "3.8.34"
        "4.1.8"
        "4.2.1"
        "4.3.1"
      End
      It "recovers from exit 64 on the stopped node in RabbitMQ $1"
        RABBITMQ_NODENAME=$p2
        local_error="cluster_status_${1}_final_2.txt"
        peer_view=$(<"cluster_status_${1}_final_0.txt")
        When call main
        The status should be success
        The stderr should eq "8 $query
$(<"$local_error")
5 -n $p0 $query
10 -n $p0 forget_cluster_node $p2
8 -n $p0 $query"
        The output should include Done
      End
    End

    It 'confirms a previously forgotten singleton via ordinal fallback'
      RABBITMQ_NODENAME=$p2
      local_view=$(table "$p2" "$p2")
      peer_view=$removed
      When call main
      The status should be success
      The stderr should eq "8 $query
5 -n $p0 $query"
      The output should include Done
    End

    It 'skips a candidate missing from its own Running list'
      RABBITMQ_NODENAME=$p2
      probe0=$(table "$p1" "$p1")
      peer_view=$removed
      When call main
      The status should be success
      The stderr should eq "8 $query
5 -n $p0 $query
5 -n $p1 $query"
      The output should include "Q=$p1"
    End

    It 'uses a non-contiguous peer listed by the leaving node only for discovery'
      RABBITMQ_NODENAME=$p2
      p5=rabbit@demo-rabbitmq-5.demo-rabbitmq-headless.test
      local_view=$(table "$p2
$p5" "$p5")
      peer_view=$(table "$p5" "$p5")
      When call main
      The status should be success
      The stderr should eq "8 $query
5 -n $p5 $query"
      The output should include "Q=$p5"
    End

    It 'skips the failed local node and probes n+1 when leaving ordinal zero'
      RABBITMQ_NODENAME=$p2
      KB_LEAVE_MEMBER_POD_NAME=demo-rabbitmq-0
      local_rc=1
      peer_view=$(table "$p1" "$p1")
      When call main
      The status should be success
      The stderr should eq "8 $query
5 -n $p1 $query"
      The output should include Done
    End

    It 'accepts a non-member without an ordinal on a healthy survivor (ML06)'
      KB_LEAVE_MEMBER_POD_NAME=definitely-not-a-member
      When call main
      The status should be success
      The stderr should eq "8 $query"
      The output should include Done
    End

    It 'distinguishes rabbitmq-1 from rabbitmq-10 in both sections'
      RABBITMQ_NODENAME=rabbit@rabbitmq-0
      KB_LEAVE_MEMBER_POD_NAME=rabbitmq-1
      local_view=$(<cluster_status_eleven.txt)
      after_forget=$(sed '/^rabbit@rabbitmq-1$/d' cluster_status_eleven.txt)
      When call main
      The status should be success
      The stderr should eq "8 $query
10 -n rabbit@rabbitmq-0 forget_cluster_node rabbit@rabbitmq-1
8 -n rabbit@rabbitmq-0 $query"
      The output should include Done
    End

    It 'allows two disk members to scale down when the sole survivor is running'
      local_view=$(table "$p0
$p2" "$p0")
      after_forget=$(table "$p0" "$p0")
      When call main
      The status should be success
      The stderr should include "10 -n $p0 forget_cluster_node $p2"
      The output should include Done
    End

    It 'classifies a majority view without Network Partitions as Unsafe'
      local_view=$(sed '/^Network Partitions$/d' cluster_status_4.3.1_baseline_0.txt)
      When call main
      The status should eq 1
      The stderr should eq "8 $query"
      The output should include Unsafe
    End

    Context 'unsafe membership'
      Parameters
        "half" "3"
        "partition" "2"
      End
      It "refuses removal from a $1 view"
        RABBITMQ_NODENAME=rabbit@rabbitmq-0
        KB_LEAVE_MEMBER_POD_NAME="rabbitmq-$2"
        local_view=$(<"cluster_status_${1}.txt")
        When call main
        The status should eq 1
        The stderr should eq "8 $query"
        The output should include Unsafe
      End
    End

    It 'counts only running disk survivors towards a majority'
      local_view=$(table "$members" "$p0
rabbit@ram
$p2")
      When call main
      The status should eq 1
      The stderr should eq "8 $query"
      The output should include Unsafe
    End

    It 'refuses to remove the last disk member even with a running RAM peer'
      local_view=$(table "$p2" "$p0")
      When call main
      The status should eq 1
      The stderr should eq "8 $query"
      The output should include Unsafe
    End

    It 'never forgets a node still running after stop_app'
      after_stop=$healthy
      When call main
      The status should eq 1
      The stderr should eq "8 $query
8 -n $p2 stop_app
8 -n $p0 $query"
      The output should include Unknown
    End

    It 'uses the peer view when stop_app times out and another attempt wins the forget race'
      stop_rc=124
      forget_error=not_a_cluster_node
      When call main
      The status should be success
      The stderr should eq "8 $query
8 -n $p2 stop_app
8 -n $p0 $query
10 -n $p0 forget_cluster_node $p2
not_a_cluster_node
8 -n $p0 $query"
      The output should include Done
    End

    It 'does not forget when the surviving majority disappears after stop_app'
      after_stop=$(table "$members" "$p0")
      When call main
      The status should eq 1
      The stderr should not include forget_cluster_node
      The output should include Unsafe
    End

    It 'rejects truncated output before selecting a query node'
      local_view=$truncated
      peer_view=$truncated
      When call main
      The status should eq 1
      The stderr should eq "8 $query
5 -n $p1 $query
5 -n rabbit@demo-rabbitmq-3.demo-rabbitmq-headless.test $query"
      The output should include Unknown
    End

    Context 'initial query with EOF inside Running Nodes'
      Parameters
        "present" "$truncated_running"
        "absent" "$truncated_removed"
      End
      It "rejects the incomplete view with the leaving node $1 in Disk Nodes"
        local_view=$2
        peer_view=$2
        When call main
        The status should eq 1
        The stderr should not include stop_app
        The stderr should not include forget_cluster_node
        The output should include Unknown
      End
    End

    It 'rejects a missing Disk heading even if a query node is running'
      local_view="No Disk Nodes
$p0
Running Nodes
$survivors
Versions"
      peer_view=$local_view
      When call main
      The status should eq 1
      The stderr should not include forget_cluster_node
      The output should include Unknown
    End

    It 'rejects a Disk section with no usable node names'
      local_view=$(table "rabbit@invalid: RabbitMQ" "$survivors")
      peer_view=$local_view
      When call main
      The status should eq 1
      The stderr should not include forget_cluster_node
      The output should include Unknown
    End

    It 'rejects nonzero cluster_status even with a plausible table'
      local_view=$removed
      peer_view=$removed
      local_rc=1
      peer_rc=1
      When call main
      The status should eq 1
      The stderr should not include forget_cluster_node
      The output should include Unknown
    End

    It 'refuses to forget after a truncated stop_app recheck'
      after_stop=$truncated
      When call main
      The status should eq 1
      The stderr should not include forget_cluster_node
      The output should include Unknown
    End

    It 'does not forget after a failed stop_app and EOF inside Running Nodes'
      stop_rc=124
      after_stop=$truncated_running
      When call main
      The status should eq 1
      The stderr should eq "8 $query
8 -n $p2 stop_app
8 -n $p0 $query"
      The output should include Unknown
    End

    Context 'failed verification'
      Parameters
        "truncated"
        "truncated-running"
        "stopped"
        "error"
      End
      It "requires verified removal after forget (recheck=$1)"
        local_view=$stopped
        case "$1" in
          truncated) after_forget=$truncated ;;
          truncated-running) after_forget=$truncated_removed ;;
          stopped) after_forget=$stopped ;;
          error) recheck_rc=124 ;;
        esac
        When call main
        The status should eq 1
        The stderr should eq "8 $query
10 -n $p0 forget_cluster_node $p2
8 -n $p0 $query"
        The output should include Unknown
      End
    End

    It 'rejects a busy lock before any CLI call'
      lock_rc=1
      When call main
      The status should eq 1
      The stderr should be blank
      The output should include lock
    End

    It 'rejects a missing leave pod before any CLI call'
      unset KB_LEAVE_MEMBER_POD_NAME
      When call main
      The status should eq 1
      The stderr should be blank
      The output should include KB_LEAVE_MEMBER_POD_NAME
    End
  End
End
