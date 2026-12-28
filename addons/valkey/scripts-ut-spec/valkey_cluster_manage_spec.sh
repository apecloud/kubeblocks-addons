# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Cluster formation and shard membership"
  Include ../cluster-scripts/roster.sh
  Include ../cluster-scripts/manage.sh

  select_shard() {
    CURRENT_SHARD_COMPONENT_SHORT_NAME=$1
    CURRENT_POD_NAME="$1-${2:-0}"
    CURRENT_SHARD_POD_FQDN_LIST=$(printf '%s\n' "$ALL_SHARDS_POD_FQDN_MAP" |
      tr ';' '\n' | sed -n "s/^$1=//p")
  }
  add_shard() {
    ALL_SHARDS_COMPONENT_SHORT_NAMES="$ALL_SHARDS_COMPONENT_SHORT_NAMES,$1:$1"
    ALL_SHARDS_POD_FQDN_MAP="$ALL_SHARDS_POD_FQDN_MAP;$1=$1-0.h${2:-}"
    select_shard "$1"
  }
  base_env() {
    sandbox=$(mktemp -d)
    changes="$sandbox/changes"
    db="$sandbox/members"
    : > "$changes"
    # id, announced hostname, slot count, parent, actual ranges
    printf 'a a-0.h 5462 - 0-5461\nb b-0.h 5461 - 5462-10922\nc c-0.h 5461 - 10923-16383\n' > "$db"
    SERVICE_PORT=6379
    MEET_CONFIRM_BUDGET=0
    ALL_SHARDS_COMPONENT_SHORT_NAMES="b:b,c:c,a:a"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h;b=b-0.h"
    select_shard a
  }
  teardown_cluster() { rm -rf "$sandbox"; }
  Before 'base_env'
  After 'teardown_cluster'

  # Stateful CLI double. Persist successful writes even when a command is
  # interrupted, so a second invocation has to re-read the current topology.
  host_resolves() { [ "$1" != "${dns_missing:-}" ]; }
  load_functions() {
    local host
    printf 'library\000body\nchecksum\000\n' > "$sandbox/reference"
    for host in "${1:-a-0.h}" b-0.h c-0.h; do
      cp "$sandbox/reference" "$sandbox/functions.$host"
    done
  }

  # Apply exactly the requested slot numbers, rejecting wrong sources,
  # repeated targets, overlapping groups and malformed commands.
  apply_groups() {
    awk -v host="$1" -v groups="$2" '
      {
        id[NR]=$1; addr[$1]=$2; parent[$1]=$4
        if ($2==host) source=$1
        for (i=5;i<=NF;i++) {
          n=split($i,b,"-")
          for (j=b[1];j<=b[n]+0;j++) owner[j+0]=$1
        }
      }
      END {
        n=split(groups,a," ")
        for (i=1;i<=n;) {
          if (a[i++]!="SLOTSRANGE") exit 1
          first=i
          while (i<=n && a[i]!="NODE") i++
          target=a[i+1]
          if (!(target in addr) || seen[target]++ || i==first || (i-first)%2) exit 1
          for (k=first;k<i;k+=2) {
            if (a[k]+0>a[k+1]+0) exit 1
            for (j=a[k]+0;j<=a[k+1]+0;j++) {
              if (owner[j]!=source) exit 1
              owner[j]=target
            }
          }
          i+=2
        }
        for (j=0;j<16384;j++) {
          who=owner[j]
          if (!who) exit 1
          count[who]++
          if (owner[j-1]!=who) start=j
          if (owner[j+1]!=who) ranges[who]=ranges[who] " " start "-" j
        }
        for (i=1;i<=NR;i++) {
          who=id[i]
          print who,addr[who],count[who]+0,parent[who] ranges[who]
        }
      }' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
  }

  command_on() {
    local host=$1
    shift
    echo "$host $*" >> "$sandbox/connections"
    # Simulate a stale address that accepts TCP but never replies.
    if [ "$host" = "${silent:-}" ]; then return 124; fi
    host_resolves "$host" && [ "$host" != "${unreachable:-}" ] || return 1
    case "$*" in
      PING) echo PONG ;;
      DBSIZE)
        if [ "$host" = "${nonempty:-}" ]; then echo 1; else echo "${size_reply:-0}"; fi ;;
      *"FUNCTION LIST")
        [[ $# == 3 && $1 == -e && $2 == FUNCTION && $3 == LIST ]] || return 1
        [ "$host" != "${function_error:-}" ] || return 1
        if [ -s "$sandbox/functions.$host" ]; then echo library; else printf '\r\n'; fi ;;
      *"FUNCTION DUMP")
        [[ $# == 5 && $1 == -e && $2 == -D && -z "$3" && $4 == FUNCTION && $5 == DUMP ]] || return 1
        [ "${function_error:-}" != dump ] || return 1
        cat "$sandbox/functions.$host" ;;
      *"FUNCTION RESTORE")
        [[ $# == 4 && $1 == -e && $2 == -x && $3 == FUNCTION && $4 == RESTORE ]] || return 1
        # A successful consumer must not mask a failed DUMP.
        if [ "${function_error:-}" = dump ]; then echo OK; return 0; fi
        cat > "$sandbox/payload" && cmp -s "$sandbox/payload" "$sandbox/reference" || return 1
        [ ! -s "$sandbox/functions.$host" ] || return 1
        case "${function_error:-}" in
          restore) return 1 ;;
          reply) echo ERR; return 0 ;;
        esac
        mv "$sandbox/payload" "$sandbox/functions.$host" || return 1
        echo "restore $host" >> "$changes"
        printf 'OK\r\n' ;;
      "CLUSTER INFO")
        if [ "$host" = "${bad_info:-}" ]; then
          printf 'cluster_state:fail\ncluster_slots_assigned:17000\ncluster_known_nodes:1\n'
        elif grep -qF " $host " "$db"; then
          printf 'cluster_state:%s\r\ncluster_slots_assigned:16384\r\ncluster_known_nodes:4\r\n' "${cluster_status:-ok}"
        elif [ -f "$sandbox/partial.$host" ]; then
          printf 'cluster_state:fail\ncluster_slots_assigned:5461\ncluster_known_nodes:1\n'
        else
          printf 'cluster_state:fail\ncluster_slots_assigned:0\ncluster_known_nodes:1\n'
        fi ;;
      "CLUSTER MYID") awk -v h="$host" '$2==h {print $1}' "$db" ;;
      "CLUSTER NODES")
        [ "$host" != "${broken_view:-}" ] || return 1
        if ! grep -qF " $host " "$db"; then
          local responder=$host
          if [ "$host" = "${fresh_target:-$host}" ]; then
            if [ -n "${flip_after_preflight:-}" ] && [ ! -f "$sandbox/view.$host" ]; then
              : > "$sandbox/view.$host"
            else
              responder=${fresh_responder:-$host}
            fi
          fi
          echo "$host" > "$sandbox/fresh"
          echo "${responder%%.*} ${fresh_endpoint:-10.0.0.4:6379@16379},$responder myself,${fresh_state:-master - 0 0 0 connected}"
          if [ -n "${extra_node:-}" ]; then echo "$extra_node"; fi
          return 0
        fi
        if [ -n "${silent:-}" ]; then echo "old $silent:6379@16379 slave,fail b 0 0 9 disconnected"; fi
        if [ -f "$sandbox/pending" ]; then
          if [ -f "$sandbox/polled" ]; then
            read -r source groups < "$sandbox/pending"
            apply_groups "$source" "$groups" || return 1
            rm "$sandbox/pending"
          else
            touch "$sandbox/polled"
          fi
        fi
        if [ -n "${interrupted_join:-}" ] && ! grep -q '^a-1 ' "$db"; then
          echo 'ghost gone.h:6379@16379 master,fail - 0 0 9 disconnected'
          if [ ! -f "$sandbox/forgot.$host" ]; then
            local addr=a-1.h:6379@16379 flags=$interrupted_join,fail
            if [ "$host" != a-0.h ]; then
              addr=${peer_addr:-$addr}
              if [[ "$addr" == *:0@0 ]]; then flags+=,noaddr; fi
            fi
            echo "old $addr $flags $old_parent 0 0 9 disconnected"
          fi
        fi
        awk -v me="$host" -v marker="${marker:-}" '
          {
            flags=($2==me ? "myself," : "") ($4=="-" ? "master" : "slave")
            printf "%s 10.0.0.%s:6379@16379,%s %s %s 0 0 9 connected", $1, NR, $2, flags, $4
            for (i=5;i<=NF;i++) printf " %s", $i
            if ($2==me && me==marker) printf " [17->-other]"
            print ""
          }' "$db" ;;
      "CLUSTER MIGRATESLOTS "*)
        shift 2
        echo "move $host $*" >> "$changes"
        if [ -n "${interrupt:-}" ] && [ "$host" = b-0.h ]; then echo "ERR busy"; return 1; fi
        if [ -n "${manual:-}" ]; then echo "ERR Slots are being manually imported"; return 1; fi
        if [ -n "${already:-}" ] && [ ! -f "$sandbox/polled" ]; then
          echo "$host $*" > "$sandbox/pending"
          echo "ERR I am already migrating slot 4096."
          return 1
        fi
        if [ -z "${drain_stuck:-}" ]; then apply_groups "$host" "$*" || return 1; fi
        printf 'OK\r\n' ;;
      "CLUSTER GETSLOTMIGRATIONS")
        printf 'name\n1\ntarget_node\nz\nstate\nfailed\nmessage\nirrelevant\n'
        printf 'name\n2\nslot-ranges\n4096\n5461\ntarget\na\nstate\nwaiting-to-pause\nmessage\nslow\n'
        printf 'name\n3\nslot_ranges\n9558-10922\ntarget_node\nb\nstate\nfailed\nmessage\n\n' ;;
      "CLUSTER RESET HARD")
        echo "reset $host" >> "$changes"
        [ "$host" = "${stuck_reset:-}" ] || rm -f "$sandbox/partial.$host"
        echo OK ;;
      "CLUSTER FORGET "*)
        echo "forget $host $3" >> "$changes"
        if [ -n "${interrupted_join:-}" ]; then
          if [ -f "$sandbox/forgot.$host" ]; then echo 'ERR Unknown node old'; return; fi
          touch "$sandbox/forgot.$host"
          echo OK
          return
        fi
        awk -v id="$3" '$1!=id' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
        echo OK ;;
      "CLUSTER MEET "*)
        local target
        read -r target < "$sandbox/fresh" || return 1
        echo "meet $host $3 $4 $5 $target" >> "$changes"
        if [ -n "${unconfirmed:-}" ]; then echo OK; return; fi
        printf '%s %s 0 -\n' "${target%%.*}" "$target" >> "$db"
        [ -z "${stop_after_meet:-}" ] || return 1
        echo OK ;;
      "CLUSTER REPLICATE "*)
        echo "replicate $host $3" >> "$changes"
        awk -v h="$host" -v p="$3" '$2==h {$4=p} {print}' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
        echo OK ;;
      *) echo "unexpected command on $host: $*" >&2; return 1 ;;
    esac
  }

  cluster_cli() {
    case "$1" in
      create)
        echo "$*" >> "$changes"
        printf 'a a-0.h 5462 - 0-5461\nb b-0.h 5461 - 5462-10922\nc c-0.h 5461 - 10923-16383\n' > "$db" ;;
      *)
        echo "unexpected cluster command: $*" >> "$changes"
        if [ -n "${silent:-}" ]; then command_on "$silent" PING; fi
        return 1 ;;
    esac
    echo OK
  }

  Describe "combined roster validation"
    roster_clean() {
      unset ALL_SHARDS_POD_FQDN_MAP
      ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-abc:shard-abc,shard-def:shard-def,shard-ghi:shard-ghi"
    }
    Before "roster_clean"

    It "parse_shard_fqdn_map hard-fails when NO roster vars are present"
      When call parse_shard_fqdn_map
      The status should be failure
      The stderr should include "phase=shard-roster"
      The stderr should include "ALL_SHARDS_POD_FQDN_MAP"
      The stderr should include "retry_safe=no"
    End

    It "parse_shard_fqdn_map hard-fails when a roster var is empty"
      export ALL_SHARDS_POD_FQDN_MAP="shard-abc=vk-shard-abc-0.h.ns.svc;shard-def="
      When call parse_shard_fqdn_map
      The status should be failure
      The stderr should include "shard-def"
    End
    It "emits sorted 'SHARD fqdns' lines when the roster is complete"
      export ALL_SHARDS_COMPONENT_SHORT_NAMES="shard-def:shard-def,shard-abc:shard-abc"
      export ALL_SHARDS_POD_FQDN_MAP="shard-def=vk-shard-def-0.h.ns.svc;shard-abc=vk-shard-abc-0.h.ns.svc,vk-shard-abc-1.h.ns.svc"
      When call parse_shard_fqdn_map
      The status should be success
      The line 1 of stdout should equal "shard-abc vk-shard-abc-0.h.ns.svc,vk-shard-abc-1.h.ns.svc"
      The line 2 of stdout should equal "shard-def vk-shard-def-0.h.ns.svc"
    End

    It "rejects a map that omits one required shard"
      export ALL_SHARDS_POD_FQDN_MAP="shard-abc=vk-shard-abc-0.h.ns.svc;shard-def=vk-shard-def-0.h.ns.svc"
      When call parse_shard_fqdn_map
      The status should be failure
      The stderr should include "is incomplete"
    End

    It "rejects empty shard entries hidden by a trailing delimiter"
      export ALL_SHARDS_POD_FQDN_MAP="shard-abc=vk-shard-abc-0.h.ns.svc;"
      When call parse_shard_fqdn_map
      The status should be failure
      The stderr should include "empty shard entry"
    End

    It "rejects one FQDN assigned to two shards"
      export ALL_SHARDS_POD_FQDN_MAP="shard-abc=vk-shared-0.h.ns.svc;shard-def=vk-shared-0.h.ns.svc"
      When call parse_shard_fqdn_map
      The status should be failure
      The stderr should include "duplicate FQDN"
    End
  End


  It "runs the coordinator on ordinal one, creates only ordinal zeros, then binds only its own replica"
    : > "$db"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-1.h,a-0.h;b=b-0.h,b-1.h"
    select_shard a 1
    When call post_provision
    The status should be success
    The contents of file "$changes" should include "create a-0.h:6379 b-0.h:6379 c-0.h:6379"
    The contents of file "$changes" should include "meet a-0.h 10.0.0.4 6379 16379 a-1.h
replicate a-1.h a"
    The contents of file "$changes" should not include "b-1.h"
    The contents of file "$changes" should not include "move"
  End

  It "does not depend on the order of current or combined FQDN lists"
    ALL_SHARDS_POD_FQDN_MAP="b=b-0.h;c=c-0.h;a=a-0.h,a-1.h"
    CURRENT_SHARD_POD_FQDN_LIST="a-1.h,a-0.h"
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq "meet a-0.h 10.0.0.4 6379 16379 a-1.h
replicate a-1.h a"
  End

  It "defers non-coordinator shards before creation"
    : > "$db"
    select_shard b
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  It "requires every pod, including nonzero ordinals, before bootstrap"
    : > "$db"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h,c-1.h;a=a-0.h;b=b-0.h"
    unreachable=c-1.h
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  It "never resets when slot evidence is outside the engine domain"
    : > "$db"
    bad_info=c-0.h
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  Describe "formation with a wrong responder"
    unformed_roster() {
      : > "$db"
      ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h;b=b-0.h,b-1.h"
      fresh_target=c-0.h
      fresh_responder=b-1.h
    }
    Before 'unformed_roster'

    It "refuses to create an empty cluster"
      When call post_provision
      The status should be failure
      The stderr should include "phase=formation retry_safe=yes"
      The contents of file "$changes" should eq ""
    End

    It "checks all pods before resetting an interrupted formation"
      touch "$sandbox/partial.a-0.h"
      When call post_provision
      The status should be failure
      The stderr should include "phase=formation retry_safe=yes"
      The contents of file "$changes" should eq ""
    End

    It "rechecks the first primary immediately before reset"
      touch "$sandbox/partial.a-0.h"
      fresh_target=a-0.h
      flip_after_preflight=1
      When call post_provision
      The status should be failure
      The stderr should include "phase=formation-reset retry_safe=yes"
      The contents of file "$changes" should eq ""
    End

    It "rechecks a nonzero ordinal after all primaries have reset"
      touch "$sandbox/partial.a-0.h"
      fresh_target=b-1.h
      fresh_responder=c-0.h
      flip_after_preflight=1
      When call post_provision
      The status should be failure
      The stderr should include "phase=formation-reset retry_safe=yes"
      The contents of file "$changes" should eq "reset a-0.h
reset b-0.h
reset c-0.h"
    End
  End

  It "resets interrupted ADDSLOTS before MEET and recreates the cluster"
    : > "$db"
    touch "$sandbox/partial.a-0.h"
    When call post_provision
    The status should be success
    The contents of file "$changes" should include "reset a-0.h
reset b-0.h
reset c-0.h
create"
  End

  It "does not recreate until all reset results are proven clean"
    : > "$db"
    touch "$sandbox/partial.a-0.h"
    stuck_reset=a-0.h
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should not include "create"
  End

  It "refuses to reset or create when any pod has data"
    : > "$db"
    touch "$sandbox/partial.b-0.h"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h,c-1.h;a=a-0.h;b=b-0.h"
    nonempty=c-1.h
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=no"
    The contents of file "$changes" should eq ""
  End

  It "never recreates a formed cluster during failover"
    add_shard aa
    cluster_status=fail
    When call post_provision
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  It "finds an existing group via nonzero ordinals when a new shard sorts first"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h,c-1.h;a=a-0.h;b=b-0.h"
    echo "cr c-1.h 0 c" >> "$db"
    add_shard 0
    bad_info=a-0.h
    When call post_provision
    The status should be success
    The contents of file "$changes" should not include "create"
    The contents of file "$changes" should include "meet b-0.h 10.0.0.4 6379 16379 0-0.h"
  End

  It "accepts a completed shard after switchover while later shards still await slots"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    printf 'a a-0.h 0 ar\nar a-1.h 5462 - 0-5461\nb b-0.h 5461 - 5462-10922\nc c-0.h 5461 - 10923-16383\n' > "$db"
    add_shard d
    select_shard a
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq ""
  End

  It "expands against the actual owner after a nonzero ordinal took over"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    printf 'a a-0.h 0 ar\nar a-1.h 5462 - 0-5461\nb b-0.h 5461 - 5462-10922\nc c-0.h 5461 - 10923-16383\n' > "$db"
    add_shard d
    When call post_provision
    The status should be success
    The contents of file "$changes" should include "move a-1.h SLOTSRANGE 4096 5461 NODE d-0"
    The contents of file "$changes" should not include "move a-0.h"
  End

  three_pod_shards() {
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h,c-1.h,c-2.h;a=a-0.h,a-1.h,a-2.h;b=b-0.h,b-1.h,b-2.h"
    local shard
    for shard in a b c; do
      echo "$shard-1 $shard-1.h 0 $shard" >> "$db"
      echo "$shard-2 $shard-2.h 0 $shard" >> "$db"
    done
    add_shard d ,d-1.h,d-2.h
    add_shard e ,e-1.h,e-2.h
    select_shard d
  }

  It "keeps both replicas per shard through slow and interrupted 3 to 5 expansion"
    three_pod_shards
    expand_three_pods() {
      interrupt=1
      post_provision && return 1
      grep -q '^d-0 d-0.h 1366 - 4096-5461$' "$db" || return 1
      select_shard e
      post_provision && return 1
      grep -q '^meet .* e-' "$changes" && return 1
      unset interrupt
      select_shard d 2
      post_provision || return 1
      select_shard e
      post_provision || return 1
      awk '$4!="-" {if (substr($2,1,1)!=substr($4,1,1)) exit 1; count[$4]++}
           $3>0 {masters[$1]=$3}
           END {
             if (NR!=15) exit 1
             for (id in masters)
               if (count[id]!=2 || masters[id]<3276 || masters[id]>3277) exit 1
           }' "$db"
    }
    When call expand_three_pods
    The status should be success
    The stderr should include "holder=d"
    The contents of file "$changes" should include "meet e-0.h 10.0.0.4 6379 16379 e-2.h
replicate e-2.h e-0"
  End

  Context "replacing a replica after PVC deletion"
    Parameters
      master -
      slave a
      master - 10.244.1.18:6379@16379
      slave a fd00::18:6379@16379
      master - fd00::18:0@0
    End
    It "forgets the dead $1 on surviving peers and joins the new replica (peer address ${3:-a-1.h})"
      ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
      select_shard a
      interrupted_join=$1
      old_parent=$2
      dns_missing=gone.h
      peer_addr=${3:-}
      if [ -z "$peer_addr" ]; then touch "$sandbox/forgot.c-0.h"; fi
      When call post_provision
      The status should be success
      The contents of file "$changes" should eq "forget b-0.h old
forget c-0.h old
forget a-0.h old
meet a-0.h 10.0.0.4 6379 16379 a-1.h
replicate a-1.h a"
    End
  End

  It "detects a foreign parent even when a later row reuses the replica hostname"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    select_shard a
    printf 'old a-1.h 0 b\na-1 a-1.h 0 a\n' >> "$db"
    When call post_provision
    The status should be failure
    The stderr should include "phase=cross-shard retry_safe=no"
    The contents of file "$changes" should eq ""
  End

  Context "cross-shard binding before the join queue"
    Parameters
      a d
      d a
      a a
    End
    It "blocks writer $2 on a confirmed foreign parent of a replica in $1"
      three_pod_shards
      echo "d-0 d-0.h 0 -" >> "$db"
      if [ "$1" = a ]; then
        sed 's/^a-2 a-2.h 0 a$/a-2 a-2.h 0 d-0/' "$db" > "$db.tmp"
        mv "$db.tmp" "$db"
      else
        echo "d-1 d-1.h 0 a" >> "$db"
      fi
      select_shard "$2"
      When call post_provision
      The status should be failure
      The stderr should include "phase=cross-shard"
      The stderr should not include "phase=join-queue"
      The contents of file "$changes" should eq ""
    End
  End

  It "repairs an interrupted replica join without moving a balanced primary's extra slot"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    select_shard a
    echo 'ar a-1.h 0 -' >> "$db"
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq "replicate a-1.h a"
  End

  It "refuses to add a different unjoined pod when ordinal zero has stale DNS"
    add_shard d
    fresh_responder=e-0.h
    When call post_provision
    The status should be failure
    The stderr should include "phase=join-view retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  It "meets a new primary once after a partial handshake without contacting a silent peer"
    add_shard d
    silent=10.244.9.9
    fresh_endpoint=fd00::4:6380@16380
    extra_node="b 10.0.0.2:6379@16379,b-0.h master - 0 0 9 connected 5462-10922
pending 10.0.0.3:6379@16379 handshake - 0 0 0 disconnected"
    When call post_provision
    The status should be success
    The contents of file "$sandbox/connections" should not include "$silent"
    The contents of file "$sandbox/connections" should include "d-0.h CLUSTER NODES
d-0.h DBSIZE
d-0.h -e FUNCTION LIST
a-0.h -e FUNCTION LIST
a-0.h CLUSTER MEET fd00::4 6380 16380"
    The contents of file "$sandbox/connections" should not include "FUNCTION DUMP"
    The contents of file "$sandbox/connections" should not include "FUNCTION RESTORE"
    The contents of file "$changes" should eq "meet a-0.h fd00::4 6380 16380 d-0.h
move a-0.h SLOTSRANGE 4096 5461 NODE d-0
move b-0.h SLOTSRANGE 9558 10922 NODE d-0
move c-0.h SLOTSRANGE 15019 16383 NODE d-0"
  End

  Context "new primary preflight"
    Parameters
      foreign join-meet yes
      noaddr join-meet yes
      slots join-meet yes
      replica join-meet yes
      failed join-meet yes
      open join-meet yes
      nonempty join-meet no
      malformed-size join-view yes
      bad-port join-meet yes
      bad-ip join-meet yes
    End
    It "rejects $1 before writing"
      add_shard d
      case "$1" in
        foreign) extra_node="alien 10.0.0.5:6379@16379 master - 0 0 9 connected" ;;
        noaddr) extra_node="alien :0@0 noaddr - 0 0 9 disconnected" ;;
        slots) fresh_state="master - 0 0 9 connected 0" ;;
        replica) fresh_state="slave a 0 0 9 connected" ;;
        failed) fresh_state="master,fail - 0 0 9 disconnected" ;;
        open) fresh_state="master - 0 0 9 connected [1-<-a]" ;;
        nonempty) nonempty=d-0.h ;;
        malformed-size) size_reply=ERR ;;
        bad-port) fresh_endpoint=10.0.0.4:6379@65536 ;;
        bad-ip) fresh_endpoint=d-0.h:6379@16379 ;;
      esac
      When call post_provision
      The status should be failure
      The stderr should include "phase=$2 retry_safe=$3"
      The contents of file "$changes" should eq ""
      The contents of file "$sandbox/connections" should not include "FUNCTION"
    End
  End

  It "streams Functions from the first healthy slot owner while the observer sends MEET"
    load_functions
    add_shard d
    bad_info=a-0.h
    When call post_provision
    The status should be success
    The contents of file "$sandbox/connections" should include "d-0.h DBSIZE
d-0.h -e FUNCTION LIST
a-0.h -e FUNCTION LIST"
    The contents of file "$sandbox/connections" should include "a-0.h -e -D  FUNCTION DUMP"
    The contents of file "$changes" should include "restore d-0.h
meet b-0.h 10.0.0.4 6379 16379 d-0.h
move a-0.h SLOTSRANGE 4096 5461 NODE d-0"
    The contents of file "$db" should include "d-0 d-0.h 4096 -"
  End

  It "streams Functions from the promoted primary when the observer is an empty replica"
    load_functions a-1.h
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    printf 'a a-0.h 0 ar\nar a-1.h 5462 - 0-5461\nb b-0.h 5461 - 5462-10922\nc c-0.h 5461 - 10923-16383\n' > "$db"
    add_shard d
    When call post_provision
    The status should be success
    The contents of file "$sandbox/connections" should include "d-0.h DBSIZE
d-0.h -e FUNCTION LIST
a-1.h -e FUNCTION LIST"
    The contents of file "$sandbox/connections" should include "a-1.h -e -D  FUNCTION DUMP"
    The contents of file "$changes" should include "restore d-0.h
meet a-0.h 10.0.0.4 6379 16379 d-0.h
move a-1.h SLOTSRANGE 4096 5461 NODE d-0"
    The contents of file "$db" should include "d-0 d-0.h 4096 -"
  End

  It "stops before Functions and MEET without a healthy slot-owning primary"
    add_shard d
    topology="a a-0.h slave ar 0 1 1 0
ar a-1.h master - 5462 0 0 0
b b-0.h master - 0 1 0 0
c - master - 10922 1 0 0"
    When call meet_isolated_node a-0.h d-0.h "$topology" empty
    The status should be failure
    The stderr should include "phase=join-view retry_safe=yes"
    The stderr should include "no healthy slot-owning primary in view of a-0.h"
    The contents of file "$sandbox/connections" should include "d-0.h DBSIZE"
    The contents of file "$sandbox/connections" should not include "FUNCTION"
    The contents of file "$sandbox/connections" should not include "CLUSTER MEET"
    The contents of file "$changes" should eq ""
  End

  It "only lists the target's Functions on retry after an unconfirmed MEET"
    load_functions
    add_shard d
    retry_meet() {
      unconfirmed=1
      post_provision && return 1
      unset unconfirmed
      post_provision
    }
    When call retry_meet
    The status should be success
    The stderr should include "phase=join-meet retry_safe=yes"
    The contents of file "$changes" should include "restore d-0.h
meet a-0.h 10.0.0.4 6379 16379 d-0.h
meet a-0.h 10.0.0.4 6379 16379 d-0.h
move a-0.h"
    The value "$(grep -c ' FUNCTION ' "$sandbox/connections" || true)" should eq 5
    The contents of file "$sandbox/connections" should include "d-0.h DBSIZE
d-0.h -e FUNCTION LIST
a-0.h CLUSTER MEET"
  End

  Context "Functions transfer failures"
    Parameters
      d-0.h join-view 1
      a-0.h join-view 2
      dump join-meet 4
      restore join-meet 4
      reply join-meet 4
    End
    It "stops before MEET and migration on $1"
      load_functions
      add_shard d
      function_error=$1
      When call post_provision
      The status should be failure
      The stderr should include "phase=$2 retry_safe=yes"
      The value "$(grep -c ' FUNCTION ' "$sandbox/connections" || true)" should eq "$3"
      The contents of file "$changes" should eq ""
    End
  End

  It "leaves Functions to replication when joining a replica"
    load_functions
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    select_shard a
    When call post_provision
    The status should be success
    The contents of file "$sandbox/connections" should not include "FUNCTION"
    The contents of file "$sandbox/connections" should include "a-1.h CLUSTER REPLICATE a
a-0.h CLUSTER NODES
a-1.h CLUSTER NODES"
  End

  It "does not migrate before the observer sees the new primary"
    add_shard d
    unconfirmed=1
    When call post_provision
    The status should be failure
    The stderr should include "phase=join-meet retry_safe=yes"
    The contents of file "$changes" should eq "meet a-0.h 10.0.0.4 6379 16379 d-0.h"
  End

  It "continues after MEET committed, then resharding was interrupted"
    load_functions
    add_shard d ,d-1.h
    resume() {
      stop_after_meet=1
      post_provision && return 1
      unset stop_after_meet
      interrupt=1
      post_provision && return 1
      unset interrupt
      post_provision && post_provision
    }
    When call resume
    The status should be success
    The stderr should include "phase=join-meet retry_safe=yes"
    The stderr should include "phase=migrate-start retry_safe=yes detail=ERR busy"
    The value "$(grep -c ' FUNCTION ' "$sandbox/connections" || true)" should eq 4
    The contents of file "$changes" should eq "restore d-0.h
meet a-0.h 10.0.0.4 6379 16379 d-0.h
move a-0.h SLOTSRANGE 4096 5461 NODE d-0
move b-0.h SLOTSRANGE 9558 10922 NODE d-0
move b-0.h SLOTSRANGE 9558 10922 NODE d-0
move c-0.h SLOTSRANGE 15019 16383 NODE d-0
meet d-0.h 10.0.0.4 6379 16379 d-1.h
replicate d-1.h d-0"
  End

  It "polls an already running job and never resends it during the attempt"
    add_shard d
    already=1
    When call post_provision
    The status should be success
    The file "$sandbox/polled" should be exist
    The contents of file "$changes" should eq "meet a-0.h 10.0.0.4 6379 16379 d-0.h
move a-0.h SLOTSRANGE 4096 5461 NODE d-0
move b-0.h SLOTSRANGE 9558 10922 NODE d-0
move c-0.h SLOTSRANGE 15019 16383 NODE d-0"
    The contents of file "$db" should eq "a a-0.h 4096 - 0-4095
b b-0.h 4096 - 5462-9557
c c-0.h 4096 - 10923-15018
d-0 d-0.h 4096 - 4096-5461 9558-10922 15019-16383"
  End

  It "splits the highest slots across ranges, grouping each destination once"
    add_shard d
    printf 'a a-0.h 5462 - 0-4799 15722-16383\nb b-0.h 5461 - 4800-10260\nc c-0.h 5461 - 10261-15721\n' > "$db"
    When call post_provision
    The status should be success
    The contents of file "$changes" should include "move a-0.h SLOTSRANGE 4096 4799 15722 16383 NODE d-0"
  End

  It "reverses a 3 to 5 expansion with one grouped command per departing master"
    grow_and_shrink() {
      add_shard d
      post_provision || return 1
      add_shard e
      post_provision || return 1
      awk '{print $1,$3}' "$db"
      shard_remove || return 1
      awk '{print $1,$3}' "$db"
      ALL_SHARDS_COMPONENT_SHORT_NAMES="b:b,c:c,a:a,d:d"
      ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h;b=b-0.h;d=d-0.h"
      select_shard d
      shard_remove || return 1
      awk '{print $1,$3}' "$db"
      grep '^move ' "$changes"
    }
    When call grow_and_shrink
    The status should be success
    The stdout should eq "a 3277
b 3277
c 3277
d-0 3277
e-0 3276
a 4096
b 4096
c 4096
d-0 4096
a 5462
b 5461
c 5461
move a-0.h SLOTSRANGE 4096 5461 NODE d-0
move b-0.h SLOTSRANGE 9558 10922 NODE d-0
move c-0.h SLOTSRANGE 15019 16383 NODE d-0
move a-0.h SLOTSRANGE 3277 4095 NODE e-0
move b-0.h SLOTSRANGE 8739 9557 NODE e-0
move c-0.h SLOTSRANGE 14200 15018 NODE e-0
move d-0.h SLOTSRANGE 15565 16383 NODE e-0
move e-0.h SLOTSRANGE 3277 4095 NODE a SLOTSRANGE 8739 9557 NODE b SLOTSRANGE 14200 15018 NODE c SLOTSRANGE 15565 16383 NODE d-0
move d-0.h SLOTSRANGE 4096 5461 NODE a SLOTSRANGE 9558 10922 NODE b SLOTSRANGE 15019 16383 NODE c"
  End

  Context "participant precheck"
    Parameters
      d-0.h
      a-0.h
      b-0.h
      c-0.h
    End
    It "stops before sending if $1 has a local open marker"
      add_shard d
      post_provision
      : > "$changes"
      marker=$1
      When call shard_remove
      The status should be failure
      The stderr should include "phase=manual-migration retry_safe=no"
      The contents of file "$changes" should eq ""
    End
  End

  It "refuses to send if the first donor cannot supply its own view"
    add_shard d
    bad_info=a-0.h
    broken_view=a-0.h
    When call post_provision
    The status should be failure
    The stderr should include "phase=migrate-read retry_safe=yes"
    The contents of file "$changes" should eq "meet b-0.h 10.0.0.4 6379 16379 d-0.h"
  End

  It "stops on a synchronous manual migration error"
    add_shard d
    manual=1
    When call post_provision
    The status should be failure
    The stderr should include "phase=manual-migration retry_safe=no"
    The contents of file "$changes" should eq "meet a-0.h 10.0.0.4 6379 16379 d-0.h
move a-0.h SLOTSRANGE 4096 5461 NODE d-0"
  End

  It "reads single slots and ordered ranges without confusing open markers with ownership"
    When call node_slot_ranges $'a host myself,master - 0 0 9 connected 19-20 [7-<-b] 3 8-12\r\nb host master - 0 0 9 connected 4-7' a
    The status should be success
    The stdout should eq "3 3
8 12
19 20"
  End

  It "defaults invalid deadlines to 20 seconds and honors decimal values"
    budgets() {
      local value
      for value in '' 0 -2 invalid 08 120; do
        VALKEY_CLUSTER_SOFT_DEADLINE=$value
        SECONDS=0
        migration_deadline
      done
    }
    When call budgets
    The status should be success
    The stdout should eq "20
20
20
20
8
120"
  End

  It "requires a readable remaining node table before any reset or forget"
    add_shard d
    post_provision
    : > "$changes"
    broken_view=b-0.h
    When call shard_remove
    The status should be failure
    The stderr should include "phase=migrate-read retry_safe=yes"
    The contents of file "$changes" should not include "move"
    The contents of file "$changes" should not include "reset"
    The contents of file "$changes" should not include "forget"
  End

  It "does not skip a DNS-pending earlier shard"
    add_shard d
    add_shard e
    dns_missing=d-0.h
    When call post_provision
    The status should be failure
    The stderr should include "holder=d"
    The contents of file "$changes" should eq ""
  End

  Context "replicas=1 concurrent expansion"
    Parameters
      e
      f
    End
    It "blocks $1 behind a partially migrated shard, using that shard's own M"
      add_shard d
      add_shard e
      if [ "$1" = f ]; then add_shard f; fi
      printf 'a a-0.h 4097 - 0-4096\nb b-0.h 4096 - 4097-8192\nc c-0.h 4096 - 8193-12288\nd-0 d-0.h 4095 - 12289-16383\n' > "$db"
      When call post_provision
      The status should be failure
      The stderr should include "holder=d"
      The contents of file "$changes" should eq ""
    End
  End

  It "keeps 3 -> 4 -> 5 -> 6 balanced and never donates zero or to another master"
    expand() {
      add_shard d
      add_shard e
      add_shard f
      local shard
      for shard in d e f; do
        select_shard "$shard"
        post_provision || return 1
        awk '{printf "%s ", $3} END{print "done"}' "$db"
      done
    }
    When call expand
    The status should be success
    The stdout should eq "4096 4096 4096 4096 done
3277 3277 3277 3277 3276 done
2731 2731 2731 2731 2730 2730 done"
    The contents of file "$changes" should not include " 0"
  End

  It "skips zero deltas and excludes its own partially filled master from donors"
    add_shard d
    printf 'a a-0.h 4096 - 0-4095\nb b-0.h 4097 - 4096-8192\nc c-0.h 4096 - 8193-12288\nd-0 d-0.h 4095 - 12289-16383\n' > "$db"
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq "move b-0.h SLOTSRANGE 8192 8192 NODE d-0"
  End

  It "requires a positive zero-slot observation before deleting a shard"
    add_shard d
    post_provision
    : > "$changes"
    VALKEY_CLUSTER_SOFT_DEADLINE=1
    drain_stuck=1
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
    The stderr should include "phase=progress retry_safe=yes detail=remaining=4096"
    The stderr should include "waiting-to-pause"
    The stderr should include "slow"
    The stderr should include "failed"
    The stderr should not include "irrelevant"
    The contents of file "$changes" should include "move d-0.h SLOTSRANGE"
    The contents of file "$changes" should not include "forget"
    The contents of file "$changes" should not include "reset"
  End

  It "uses a healthy nonzero ordinal for removal and permits expansion after draining"
    add_shard d
    remove_and_expand() {
      post_provision || return 1
      ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h;d=d-0.h"
      echo 'ar a-1.h 0 a' >> "$db"
      # A transient INFO failure on ordinal 0 must not disable another vantage.
      bad_info=a-0.h
      shard_remove || return 1
      unset bad_info
      post_provision
    }
    When call remove_and_expand
    The status should be success
    The contents of file "$changes" should include "move d-0.h SLOTSRANGE 4096 5461 NODE a"
    The contents of file "$changes" should include "forget c-0.h d-0"
    The contents of file "$changes" should include "move a-0.h SLOTSRANGE 4096 5461 NODE d-0"
  End
End
