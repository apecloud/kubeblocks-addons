# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Cluster member changes and switchover"
  Include ../cluster-scripts/roster.sh
  Include ../cluster-scripts/member.sh
  Include ../cluster-scripts/switchover.sh

  prepare_members() {
    sandbox=$(mktemp -d)
    writes="$sandbox/writes"
    : > "$writes"
    SERVICE_PORT=6379
    CURRENT_SHARD_COMPONENT_SHORT_NAME=a
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-2.h,a-1.h
    ALL_SHARDS_COMPONENT_SHORT_NAMES="a:a,b:b"
    ALL_SHARDS_POD_FQDN_MAP="a=$CURRENT_SHARD_POD_FQDN_LIST;b=b-0.h"
    KB_JOIN_MEMBER_POD_FQDN=a-1.h
    KB_LEAVE_MEMBER_POD_FQDN=a-1.h
    KB_SWITCHOVER_CURRENT_FQDN=a-0.h
    KB_SWITCHOVER_ROLE=primary
    unset KB_SWITCHOVER_CANDIDATE_FQDN
    SWITCHOVER_CONFIRM_BUDGET=0
    echo a-0.h > "$sandbox/primary"
  }
  cleanup_members() { rm -rf "$sandbox"; }
  Before 'prepare_members'
  After 'cleanup_members'

  host_resolves() { [ "$1" != "${gone:-}" ]; }
  # A replacement PVC has a new ID (a-1). Until MEET only the
  # surviving peers know the previous occupant of the same address.
  replacement_view() {
    local host=$1 id=old flags=master,fail parent=- link=disconnected slots=""
    if [ "$host" = a-1.h ]; then
      echo 'a-1 a-1.h:6379@16379 myself,master - 0 0 0 connected'
      if [ "$replacement" = joined ]; then echo 'a-0 a-0.h:6379@16379 master - 0 0 9 connected 0-4'; fi
      return 0
    fi
    if [[ "$host" == b-0.h && "$replacement" == unreadable ]]; then return 1; fi
    local me="" addr=a-1.h:6379@16379
    if [ "$host" = a-0.h ]; then me=myself,; fi
    if [ "$replacement" = promoted ]; then
      echo "a-0 a-0.h:6379@16379 ${me}slave old 0 0 9 connected"
    else
      echo "a-0 a-0.h:6379@16379 ${me}master - 0 0 9 connected 0-4"
    fi
    me=""
    if [ "$host" = b-0.h ]; then
      me=myself,
      addr=${peer_addr:-$addr}
      if [[ "$addr" == *:0@0 ]]; then flags+=,noaddr; fi
    fi
    echo "b-0 b-0.h:6379@16379 ${me}master - 0 0 9 connected 5-16383"
    if [ -f "$sandbox/forgot.$host" ]; then return 0; fi
    case "$replacement" in
      replicate) flags=slave,fail; parent=a-0 ;;
      healthy) flags=slave; parent=a-0; link=connected ;;
      promoted) flags=master; link=connected; slots=0-4 ;;
      duplicate) echo 'other a-1.h:6379@16379 master,fail - 0 0 9 disconnected' ;;
      conflict) if [ "$host" = b-0.h ]; then id=other; fi ;;
      slots) if [ "$host" = b-0.h ]; then slots=4; fi ;;
      open) slots='[4-<-a-0]' ;;
      follower) echo 'child child.h:6379@16379 slave old 0 0 9 connected' ;;
      noaddr) echo 'unknown :0@0 noaddr - 0 0 9 disconnected' ;;
      peer-healthy) if [ "$host" = b-0.h ]; then link=connected; flags=master; fi ;;
      new-id) echo 'a-1 other.h:6379@16379 master - 0 0 9 connected' ;;
    esac
    echo "$id $addr $flags $parent 0 0 9 $link $slots"
  }
  command_on() {
    local host=$1 primary fqdn flags link owner slots id
    shift
    host_resolves "$host" || return 1
    case "$*" in
      PING) echo PONG ;;
      "CLUSTER INFO") printf 'cluster_state:ok\ncluster_slots_assigned:16384\ncluster_known_nodes:4\n' ;;
      "CLUSTER NODES")
        if [ -n "${replacement:-}" ] && [ ! -f "$sandbox/met" ]; then
          replacement_view "$host"
          return
        fi
        if [ "$host" = a-1.h ]; then
          host=${responder:-$host}
          if [ -n "${absent:-}" ] && [ ! -f "$sandbox/met" ]; then
            echo "${host%%.*} 10.0.0.1:6379@16379,$host myself,master - 0 0 0 connected"
            return
          fi
        fi
        if [ -f "$sandbox/forgot" ] && [ "$host" = b-0.h ]; then
          case "${bad_read:-}" in
            error) return 1 ;;
            empty) return 0 ;;
            malformed) echo 'ERR NOAUTH'; return 0 ;;
            partial) echo 'b b-0.h:6379 myself,master - 0 0 7 connected 5-16383'; return 1 ;;
          esac
        fi
        primary=$(cat "$sandbox/primary")
        if [ "$host" = "${duplicate_on:-}" ]; then
          echo "old a-1.h:6379@16379 $duplicate_role,fail $duplicate_parent 0 0 9 disconnected"
        fi
        if [[ "$host" == "${other:-}" || "$host" == "${foreign:-}" ]]; then echo "foreign query" >> "$writes"; fi
        for fqdn in ${pods:-a-0.h a-1.h a-2.h b-0.h}; do
          id="${fqdn%%.*}"
          flags=slave
          link=connected
          slots=""
          owner="${primary%%.*}"
          case "$fqdn" in
            b-0.h|"${other:-}") flags=master; slots=5-16383; owner=- ;;
            b-1.h) owner=b-0 ;;
            "$primary") flags=master; slots=0-4; owner=- ;;
            a-1.h)
              if [ -n "${absent:-}" ] && [ ! -f "$sandbox/met" ]; then continue; fi
              if [ -f "$sandbox/forgot" ] && [ -z "${residue:-}" ]; then continue; fi
              if [ -n "${wrong:-}" ] && [ ! -f "$sandbox/repaired" ]; then owner=b-0; fi
              if [ -n "${failed:-}" ]; then flags=slave,fail; link=disconnected; fi
              if [ -n "${split:-}" ]; then flags=master; slots=4; owner=-; fi
              if [[ -n "${empty_master:-}" && ( ! -f "$sandbox/repaired" || ( "$host" = a-1.h && -n "${local_lag:-}" ) ) ]]; then
                flags=master; owner=-
              fi
              if [ -n "${id_only:-}" ] && [ "$host" = b-0.h ]; then id=old; fi ;;
          esac
          if [ "$host" = "$fqdn" ]; then flags="myself,$flags"; fi
          echo "$id $fqdn:6379@16379 $flags $owner 0 0 9 $link $slots"
        done ;;
      "CLUSTER MYID") echo "${host%%.*}" ;;
      "CLUSTER REPLICATE "*)
        echo "bind $host $3" >> "$writes"
        touch "$sandbox/repaired"
        echo OK ;;
      "CLUSTER FAILOVER")
        echo "promote $host" >> "$writes"
        if [ -z "${no_promotion:-}" ]; then echo "$host" > "$sandbox/primary"; fi
        echo OK ;;
      "CLUSTER RESET HARD")
        echo "reset $host" >> "$writes"
        echo OK ;;
      "CLUSTER FORGET "*)
        echo "forget $host $3" >> "$writes"
        if [ -n "${replacement:-}" ]; then
          if [ -f "$sandbox/forgot.$host" ]; then echo 'ERR Unknown node old'; return; fi
          if [ "$host" = b-0.h ]; then
            case "$replacement" in
              rejected) echo 'ERR denied'; return ;;
              residue) echo OK; return ;;
              forgotten-node) touch "$sandbox/forgot.a-0.h" ;;
            esac
          fi
          touch "$sandbox/forgot.$host"
          printf 'OK\r\n'
          return
        fi
        touch "$sandbox/forgot"
        echo OK ;;
      *) return 1 ;;
    esac
  }
  cluster_cli() {
    echo "$*" >> "$writes"
    touch "$sandbox/met"
    return 1
  }

  Context "stale DNS for a-1.h"
    It "refuses to add a different unjoined pod as a replica"
      absent=1
      responder=b-1.h
      When call member_join
      The status should be failure
      The stderr should include "phase=join-view retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
    It "refuses to reset another shard's replica"
      pods="a-0.h a-1.h a-2.h b-0.h b-1.h"
      ALL_SHARDS_POD_FQDN_MAP+=",b-1.h"
      responder=b-1.h
      When call member_leave
      The status should be failure
      The stderr should include "phase=remove-reset retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
    It "refuses to promote another shard's replica"
      pods="a-0.h a-1.h a-2.h b-0.h b-1.h"
      ALL_SHARDS_POD_FQDN_MAP+=",b-1.h"
      responder=b-1.h
      KB_SWITCHOVER_CANDIDATE_FQDN=a-1.h
      When call switchover
      The status should be failure
      The stderr should include "phase=candidate-state retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
  End

  It "normalizes IPv6 noaddr without discarding announced or hex-only hostnames"
    raw="b b-0.h:6379@16379 myself,master - 0 0 9 connected
old fd00::18:0@0 master,fail,noaddr - 0 0 9 disconnected
named fd00::18:0@0,other.h master,fail,noaddr - 0 0 9 disconnected
hex dead.beef:0@0 master,fail,noaddr - 0 0 9 disconnected"
    When call parse_view "$raw"
    The status should be success
    The line 2 of stdout should eq "old - master - 0 0 0 0"
    The line 3 of stdout should eq "named other.h master - 0 0 0 0"
    The line 4 of stdout should eq "hex dead.beef master - 0 0 0 0"
  End

  Context "same ordinal after PVC deletion"
    Parameters
      meet
      replicate
      gossip-ipv4 10.244.1.18:6379@16379
      gossip-ipv6 fd00::18:6379@16379
      gossip-noaddr fd00::18:0@0
      forgotten-node
    End
    It "forgets the old ID on the observer last and joins the new ID ($1)"
      replacement=$1
      peer_addr=${2:-}
      if [ "$1" = replicate ]; then touch "$sandbox/forgot.b-0.h"; fi
      When call member_join
      The status should be success
      The contents of file "$writes" should eq "forget b-0.h old
forget a-0.h old
add-node a-1.h:6379 a-0.h:6379 --cluster-slave --cluster-master-id a-0"
    End
  End
  Context "unsafe same-address replacement"
    Parameters
      healthy join-stale
      promoted join-confirm
      duplicate join-stale
      conflict join-stale
      slots join-stale
      open join-stale
      follower join-stale
      noaddr join-stale
      peer-healthy join-stale
      other-host join-stale 10.244.1.18:6379@16379,other.h
      invalid-ipv4 join-stale 999.1.1.1:6379@16379
      ip-prefix join-stale 10.0.0.1.h:6379@16379
      hex-host join-stale dead.beef:6379@16379
      new-id join-stale
      unreadable join-stale
      joined join-stale
    End
    It "refuses $1 before writing"
      replacement=$1
      peer_addr=${3:-}
      When call member_join
      The status should be failure
      The stderr should include "phase=$2 retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
  End
  Context "uncertain cleanup"
    Parameters
      rejected
      residue
    End
    It "does not add the new node after $1"
      replacement=$1
      When call member_join
      The status should be failure
      The stderr should include "phase=join-forget retry_safe=yes"
      The contents of file "$writes" should include "forget b-0.h old"
      The contents of file "$writes" should not include "add-node"
    End
  End

  It "rejects a target ID announced under another hostname alongside a bound replica"
    When call replica_bound "old a-1.h slave a-0 0 1 0 0
new other.h slave a-0 0 1 0 0" a-1.h a-0 new
    The status should be failure
  End
  It "does not accept an observer-only binding after REPLICATE"
    empty_master=1
    local_lag=1
    When call member_join
    The status should be failure
    The stderr should include "phase=join-confirm retry_safe=yes"
    The contents of file "$writes" should eq "bind a-1.h a-0"
  End
  It "replays a join that already succeeded"
    When call member_join
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "joins on an existing pod whose local roster predates the new ordinal"
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-2.h
    KB_JOIN_MEMBER_POD_FQDN=a-1.h
    When call member_join
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "recognizes the promoted joiner when both lists predate the scale-out"
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-2.h
    ALL_SHARDS_POD_FQDN_MAP="a=$CURRENT_SHARD_POD_FQDN_LIST;b=b-0.h"
    echo a-1.h > "$sandbox/primary"
    When call member_join
    The status should be success
    The contents of file "$writes" should eq ""
  End
  Context "promoted joiner replay"
    Parameters
      a-0.h master -
      a-0.h slave a-1
      a-1.h master -
    End
    It "rejects a duplicate hostname on $1 with a stale $2"
      echo a-1.h > "$sandbox/primary"
      duplicate_on=$1
      duplicate_role=$2
      duplicate_parent=$3
      When call member_join
      The status should be failure
      The stderr should include "phase=join-confirm retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
  End
  It "never adopts a joiner from another shard"
    KB_JOIN_MEMBER_POD_FQDN=b-0.h
    When call member_join
    The status should be failure
    The stderr should include "phase=join-roster"
    The contents of file "$writes" should eq ""
  End
  It "does not demote a joiner promoted to shard primary"
    echo a-1.h > "$sandbox/primary"
    When call member_join
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "rejects a cross-shard parent after add-node partially commits"
    absent=1
    wrong=1
    When call member_join
    The status should be failure
    The stderr should include "phase=cross-shard"
    The contents of file "$writes" should include "add-node a-1.h:6379"
    The contents of file "$writes" should not include "bind"
  End
  It "does not reset a leaving replica that belongs to a foreign primary"
    wrong=1
    When call member_leave
    The status should be failure
    The stderr should include "phase=cross-shard"
    The contents of file "$writes" should eq ""
  End
  It "never converts a slot-owning split master"
    split=1
    When call member_join
    The status should be failure
    The stderr should include "retry_safe="
    The contents of file "$writes" should eq ""
  End
  It "repairs an empty master left by an interrupted MEET"
    empty_master=1
    When call member_join
    The status should be success
    The contents of file "$writes" should eq "bind a-1.h a-0"
  End
  It "does not accept a disconnected joining replica"
    failed=1
    When call member_join
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should eq ""
  End
  It "requires a join target"
    unset KB_JOIN_MEMBER_POD_FQDN
    When call member_join
    The status should be failure
    The stderr should include "retry_safe=no"
  End
  It "promotes a replica bound to the departing master before reset"
    echo a-1.h > "$sandbox/primary"
    When call member_leave
    The status should be success
    The contents of file "$writes" should include "promote a-0.h
reset a-1.h"
    The contents of file "$writes" should include "forget b-0.h a-1"
  End
  It "will not reset a master before the new owner is confirmed"
    echo a-1.h > "$sandbox/primary"
    no_promotion=1
    When call member_leave
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should not include "reset"
  End
  It "proves a surviving master and collects all old identities when DNS is gone"
    gone=a-1.h
    id_only=1
    When call member_leave
    The status should be success
    The contents of file "$writes" should include "forget a-0.h old"
    The contents of file "$writes" should include "forget b-0.h a-1"
    The contents of file "$writes" should not include "reset"
  End
  It "refuses to forget an unreachable master without another slot owner"
    gone=a-1.h
    echo a-1.h > "$sandbox/primary"
    When call member_leave
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should eq ""
  End
  It "accepts a fully absent member on replay"
    gone=a-1.h
    absent=1
    When call member_leave
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "checks all node tables even when the leaving member is already gone"
    gone=a-1.h
    residue=1
    When call member_leave
    The status should be failure
    The stderr should include "retry_safe=yes"
  End
  Context "absence proof"
    Parameters
      error ''
      partial ''
      empty a-1.h
      malformed a-1.h
    End
    It "fails closed on $1 post-forget reads with gone=$2"
      bad_read="$1"
      gone="$2"
      When call member_leave
      The status should be failure
      The stderr should include "retry_safe=yes"
      The contents of file "$writes" should include "forget b-0.h"
    End
  End
  It "rejects an incomplete roster before destructive leave"
    ALL_SHARDS_POD_FQDN_MAP=a=a-0.h,a-1.h
    When call member_leave
    The status should be failure
    The stderr should include "phase=shard-roster"
    The contents of file "$writes" should eq ""
  End
  It "rejects a map missing a surviving replica before reset or forget"
    ALL_SHARDS_POD_FQDN_MAP="a=a-0.h,a-1.h;b=b-0.h"
    When call member_leave
    The status should be failure
    The stderr should include "phase=leave-roster"
    The contents of file "$writes" should eq ""
  End
  It "does not skip unreachable remaining pods"
    gone=b-0.h
    When call member_leave
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should eq ""
  End

  Context "switchover after replica scale-out"
    scale_out() {
      domain=vk-shard-a1x-headless.demo.svc.cluster.local
      old=vk-shard-a1x-0.$domain
      added=vk-shard-a1x-1.$domain
      third=vk-shard-a1x-2.$domain
      other=vk-shard-b2y-0.$domain
      foreign=vk-shard-a1x-3.vk-shard-a1x-headless.other.svc.cluster.local
      KB_SWITCHOVER_CURRENT_FQDN=$old
      CURRENT_SHARD_POD_FQDN_LIST=$old
      ALL_SHARDS_POD_FQDN_MAP="a=$old;b=$other"
      pods="$old $added $other $foreign"
      echo "$old" > "$sandbox/primary"
    }
    Before 'scale_out'

    Context "stale shard lists"
      Parameters
        automatic 1 2
        targeted 2 3
      End
      It "promotes once and confirms a replay for $1 switchover after $2 to $3 Pods"
        expected=$added
        if [ "$1" = targeted ]; then
          CURRENT_SHARD_POD_FQDN_LIST="$old,$added"
          ALL_SHARDS_POD_FQDN_MAP="a=$old,$added;b=$other"
          pods="$pods $third"
          KB_SWITCHOVER_CANDIDATE_FQDN=$third
          expected=$third
        fi
        replay() {
          local original=$CURRENT_SHARD_POD_FQDN_LIST
          switchover && switchover && [ "$original" = "$CURRENT_SHARD_POD_FQDN_LIST" ]
        }
        When call replay
        The status should be success
        The contents of file "$writes" should eq "promote $expected"
      End
    End
    It "uses a new current and candidate even if the current view is unavailable"
      pods="$pods $third"
      gone=$added
      echo "$added" > "$sandbox/primary"
      KB_SWITCHOVER_CURRENT_FQDN=$added
      KB_SWITCHOVER_CANDIDATE_FQDN=$third
      When call switchover
      The status should be success
      The contents of file "$writes" should eq "promote $third"
    End
    Context "foreign hosts"
      Parameters
        other
        foreign
      End
      It "rejects $1 as candidate"
        KB_SWITCHOVER_CANDIDATE_FQDN=${!1}
        When call switchover
        The status should be failure
        The stderr should include "phase=candidate retry_safe=no"
        The contents of file "$writes" should eq ""
      End
      It "rejects $1 as current without querying it"
        KB_SWITCHOVER_CURRENT_FQDN=${!1}
        When call switchover
        The status should be failure
        The stderr should include "phase=env-contract retry_safe=no"
        The contents of file "$writes" should eq ""
      End
    End
  End

  It "chooses the first sorted healthy replica"
    When call switchover
    The status should be success
    The contents of file "$writes" should eq "promote a-1.h"
  End
  It "skips a lower ordinal bound to a foreign master"
    wrong=1
    When call switchover
    The status should be success
    The contents of file "$writes" should eq "promote a-2.h"
  End
  It "skips disconnected replicas"
    failed=1
    When call switchover
    The status should be success
    The contents of file "$writes" should eq "promote a-2.h"
  End
  It "does not switch again on automatic replay after the old primary stepped down"
    echo a-2.h > "$sandbox/primary"
    When call switchover
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "replays an explicit switchover after promotion"
    KB_SWITCHOVER_CANDIDATE_FQDN=a-1.h
    echo a-1.h > "$sandbox/primary"
    When call switchover
    The status should be success
    The contents of file "$writes" should eq ""
  End
  It "refuses foreign candidates"
    KB_SWITCHOVER_CANDIDATE_FQDN=b-0.h
    When call switchover
    The status should be failure
    The stderr should include "retry_safe=no"
    The contents of file "$writes" should eq ""
  End
  It "refuses a misbound explicit candidate"
    wrong=1
    KB_SWITCHOVER_CANDIDATE_FQDN=a-1.h
    When call switchover
    The status should be failure
    The stderr should include "phase=cross-shard"
    The stderr should not include "phase=candidate-state"
    The contents of file "$writes" should eq ""
  End
  Context "switchover after the current pod loses its primary label"
    Parameters:matrix
      secondary ""
      explicit ""
    End
    It "confirms a completed switch (role=$1, candidate=$2)"
      KB_SWITCHOVER_ROLE=$1
      KB_SWITCHOVER_CANDIDATE_FQDN=${2:+a-1.h}
      echo a-1.h > "$sandbox/primary"
      When call switchover
      The status should be success
      The contents of file "$writes" should eq ""
    End
    It "refuses a new switch while current owns the slots (role=$1, candidate=$2)"
      KB_SWITCHOVER_ROLE=$1
      KB_SWITCHOVER_CANDIDATE_FQDN=${2:+a-1.h}
      When call switchover
      The status should be failure
      The stderr should include "phase=env-contract retry_safe=no"
      The contents of file "$writes" should eq ""
    End
    It "rejects an unhealthy former primary (role=$1, candidate=$2)"
      KB_SWITCHOVER_ROLE=$1
      KB_SWITCHOVER_CURRENT_FQDN=a-1.h
      KB_SWITCHOVER_CANDIDATE_FQDN=${2:+a-2.h}
      echo a-2.h > "$sandbox/primary"
      failed=1
      When call switchover
      The status should be failure
      The stderr should include "phase=env-contract retry_safe=no"
      The contents of file "$writes" should eq ""
    End
  End
  It "rejects a replay when another pod owns the candidate's expected slots"
    KB_SWITCHOVER_ROLE=secondary
    KB_SWITCHOVER_CANDIDATE_FQDN=a-1.h
    echo a-2.h > "$sandbox/primary"
    When call switchover
    The status should be failure
    The stderr should include "phase=env-contract retry_safe=no"
    The contents of file "$writes" should eq ""
  End
  It "does not assume a successful FAILOVER reply proves slot transfer"
    no_promotion=1
    When call switchover
    The status should be failure
    The stderr should include "retry_safe=yes"
  End
End
