# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Cluster shard removal after HARD RESET"
  Include ../cluster-scripts/roster.sh
  Include ../cluster-scripts/manage.sh

  setup_removal() {
    sandbox=$(mktemp -d)
    writes="$sandbox/writes"
    : > "$writes"
    CURRENT_SHARD_COMPONENT_SHORT_NAME=d
    CURRENT_POD_NAME=d-1
    CURRENT_SHARD_POD_FQDN_LIST=d-0.h,d-1.h
    ALL_SHARDS_COMPONENT_SHORT_NAMES=a:a,b:b,c:c,d:d
    ALL_SHARDS_POD_FQDN_MAP="a=a-0.h;b=b-0.h;c=c-0.h;d=$CURRENT_SHARD_POD_FQDN_LIST"
    SERVICE_PORT=6379
  }
  cleanup_removal() { rm -rf "$sandbox"; }
  Before 'setup_removal'
  After 'cleanup_removal'

  # Each surviving observer forgets independently. A reset target sees
  # only its new local identity, even when the old IDs still circulate.
  host_resolves() { [ "$1" != "${missing:-}" ]; }
  nodes() {
    local host=$1 row flags id slot departing
    if [ -f "$sandbox/reset.$host" ]; then
      if [ "${fault:-}" = drift ] && [ -f "$sandbox/checked.$host" ]; then local_slots=9; fi
      touch "$sandbox/checked.$host"
      echo "new-$host $host:6379@16379 myself,master - 0 0 0 connected ${local_slots:-}"
      return
    fi
    if [ "$host" = c-0.h ]; then
      case "${fault:-}" in
        unreadable) return 1 ;;
        empty) return 0 ;;
        malformed) echo ERR; return ;;
        partial) echo "c c-0.h:6379@16379 myself,master - 0 0 1 connected 11000-16383"; return ;;
        after) if [ -f "$sandbox/forgot.$host.old-0" ]; then return 1; fi ;;
      esac
    fi
    if [ -f "$sandbox/drain" ]; then
      local a="0-4095" b="5462-9557" c="10923-15018" receiver=b
      departing="4096-5461 9558-10922 15019-16383"
      if [ -f "$sandbox/partial" ]; then
        b="5462-10922"
        departing="4096-5461 15019-16383"
      fi
      if [ -n "${promoted:-}" ]; then receiver=b2; fi
      case "${fault:-}" in
        gap) c="10923-15017" ;;
        overlap) c="10922-15017" ;;
        missing) b="" ;;
      esac
      for row in a-0.h b-0.h c-0.h; do
        flags=master
        [ "$host" != "$row" ] || flags=myself,master
        case "$row" in
          a-0.h) id=a; slot=$a ;;
          b-0.h) id=$receiver; slot=$b ;;
          c-0.h) id=c; slot=$c ;;
        esac
        echo "$id $row:6379@16379 $flags - 0 0 9 connected $slot"
      done
    else
      departing=""
      drained_nodes "$host"
    fi
    leaving_nodes "$host"
  }
  drained_nodes() {
    local host=$1 row slot flags
    for row in a-0.h b-0.h c-0.h; do
      flags=master
      [ "$host" != "$row" ] || flags=myself,master
      case "$row" in
        a-0.h) slot=0-5499 ;;
        b-0.h) slot=5500-10999 ;;
        c-0.h) slot=11000-16383 ;;
      esac
      if [ -f "$sandbox/partial" ]; then
        case "$row" in
          a-0.h) slot="0-4095 4097-5461" ;;
          b-0.h) slot="4096 5462-10922" ;;
          c-0.h) slot=10923-16383 ;;
        esac
      fi
      if [ "${fault:-}" = overlap ] && [ "$host" = c-0.h ] && [ "$row" = "$host" ]; then
        # The arithmetic count is 16384 but one slot is missing and one is duplicated.
        slot=10999-16382
      fi
      if [ "${fault:-}" = open ] && [ "$host" = c-0.h ] && [ "$row" = "$host" ]; then
        slot="$slot [12001->-a]"
      fi
      local id=${row%%-*}
      if [ "$id" = b ] && [ -n "${promoted:-}" ]; then id=b2; fi
      echo "$id $row:6379@16379 $flags - 0 0 9 connected $slot"
    done
  }
  leaving_nodes() {
    local host=$1 row flags addr id slot
    for row in d-0.h d-1.h; do
      id=old-${row:2:1}
      if [ -f "$sandbox/forgot.$host.$id" ] && [ "${fault:-}" != residue ]; then continue; fi
      flags=master
      if [ "$row" = d-1.h ]; then flags=slave; fi
      [ "$row" != "$host" ] || flags="myself,$flags"
      if [ ! -f "$sandbox/reset.$row" ]; then
        if [ "$row" = d-1.h ]; then
          echo "$id $row:6379@16379 $flags old-0 0 0 9 connected"
        else
          echo "$id $row:6379@16379 $flags - 0 0 9 connected $departing"
        fi
        continue
      fi
      addr="$row:6379@16379"
      flags="$flags,fail"
      slot=""
      if [ "$host" = b-0.h ] || [ "${fault:-}" = anonymous ]; then
        flags="$flags,noaddr"
        addr=:0@0
      fi
      if [ "$host" = c-0.h ] && [ "$row" = d-0.h ]; then
        case "${fault:-}" in
          conflict) addr="b-0.h:6379@16379" ;;
          hidden) addr=:0@0; flags=master,noaddr,fail; slot=7 ;;
          foreign) echo "other :0@0 master,noaddr - 0 0 1 disconnected" ;;
          owned) slot=100 ;;
          importing) slot="[100-<-a]" ;;
        esac
      fi
      echo "$id $addr $flags - 0 0 9 disconnected $slot"
    done
  }

  command_on() {
    local host=$1
    shift
    case "$*" in
      "CLUSTER INFO") printf 'cluster_state:ok\ncluster_slots_assigned:16384\ncluster_known_nodes:5\n' ;;
      "CLUSTER NODES") nodes "$host" ;;
      "CLUSTER MIGRATESLOTS "*)
        echo "$host $*" >> "$writes"
        if [ ! -f "$sandbox/partial" ]; then
          touch "$sandbox/partial"
        else
          rm "$sandbox/drain"
        fi
        echo OK ;;
      "CLUSTER RESET HARD")
        if [ -f "$sandbox/drain" ]; then echo unsafe >> "$writes"; return 1; fi
        echo "reset $host" >> "$writes"
        touch "$sandbox/reset.$host"
        echo OK ;;
      "CLUSTER FORGET "*)
        [ "$host" != "${stop_before:-}" ] || return 1
        echo "forget $host $3" >> "$writes"
        if [ -f "$sandbox/forgot.$host.$3" ]; then echo "ERR Unknown node"; return; fi
        touch "$sandbox/forgot.$host.$3"
        echo OK ;;
      *) return 1 ;;
    esac
  }

  It "replans after B alone succeeds and a new B primary takes over"
    resume_drain() {
      touch "$sandbox/drain"
      VALKEY_CLUSTER_SOFT_DEADLINE=1
      shard_remove && return 1
      grep -Eq 'reset|forget|unsafe' "$writes" && return 1
      promoted=1
      shard_remove || return 1
      head -4 "$writes"
    }
    When call resume_drain
    The status should be success
    The stderr should include "phase=progress retry_safe=yes detail=remaining=2731"
    The stdout should eq "d-0.h CLUSTER MIGRATESLOTS SLOTSRANGE 4096 5461 NODE a SLOTSRANGE 9558 10922 NODE b SLOTSRANGE 15019 16383 NODE c
d-0.h CLUSTER MIGRATESLOTS SLOTSRANGE 4096 4096 NODE b2 SLOTSRANGE 4097 5461 NODE a SLOTSRANGE 15019 16383 NODE c
reset d-0.h
reset d-1.h"
  End

  Context "unsafe drain"
    Parameters
      gap
      overlap
      missing
    End
    It "rejects $1 before migrating or resetting"
      touch "$sandbox/drain"
      fault=$1
      When call shard_remove
      The status should be failure
      The stderr should include "phase=migrate-plan retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
  End

  Context "interrupted FORGET sweep"
    Parameters
      a-0.h
      b-0.h
    End
    It "replays after both IDs change, interrupted before FORGET on $1"
      resume_removal() {
        stop_before=$1
        shard_remove && return 1
        [ -f "$sandbox/reset.d-0.h" ] && [ -f "$sandbox/reset.d-1.h" ] || return 1
        if [ "$1" = b-0.h ]; then
          [ -f "$sandbox/forgot.a-0.h.old-0" ] || return 1
        fi
        unset stop_before
        shard_remove || return 1
        local host
        for host in a-0.h b-0.h c-0.h; do
          [ -f "$sandbox/forgot.$host.old-0" ] && [ -f "$sandbox/forgot.$host.old-1" ] || return 1
          nodes "$host" | grep -Eq 'old-|d-[01][.]h' && return 1
        done
        shard_remove || return 1
        grep -c '^reset ' "$writes"
      }
      When call resume_removal "$1"
      The status should be success
      The stdout should eq 2
      The stderr should include "phase=remove-forget"
      The contents of file "$writes" should not include "new-"
    End
  End

  Context "unproven cleanup"
    Parameters
      unreadable
      empty
      malformed
      partial
      drift
      overlap
      open
      importing
      owned
      conflict
      hidden
      anonymous
      foreign
    End
    It "emits no writes on $1 survivor evidence"
      touch "$sandbox/reset.d-0.h" "$sandbox/reset.d-1.h"
      fault=$1
      When call shard_remove
      The status should be failure
      The stderr should include "action=shardRemove"
      The stderr should include "retry_safe=yes"
      The contents of file "$writes" should eq ""
    End
  End

  It "cannot skip a remaining peer whose DNS is missing"
    touch "$sandbox/reset.d-0.h" "$sandbox/reset.d-1.h"
    missing="b-0.h"
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should eq ""
  End

  It "requires a fresh zero-slot view on the departing pod"
    touch "$sandbox/reset.d-0.h" "$sandbox/reset.d-1.h"
    local_slots=9
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$writes" should eq ""
  End

  Context "absence proof"
    Parameters
      after
      residue
    End
    It "fails if $1 prevents positive confirmation on a single survivor"
      touch "$sandbox/reset.d-0.h" "$sandbox/reset.d-1.h"
      fault=$1
      When call shard_remove
      The status should be failure
      The stderr should include "phase=remove-confirm"
      The contents of file "$writes" should include "forget c-0.h old-0"
    End
  End
End
