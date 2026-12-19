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
    # id, announced hostname, slot count, parent
    printf 'a a-0.h 5461 -\nb b-0.h 5462 -\nc c-0.h 5461 -\n' > "$db"
    SERVICE_PORT=6379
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
  mark_pair() {
    echo '[17->-b]' > "$sandbox/a-0.h.mark"
    echo '[17-<-a]' > "$sandbox/b-0.h.mark"
  }
  command_on() {
    local host=$1
    shift
    host_resolves "$host" && [ "$host" != "${unreachable:-}" ] || return 1
    case "$*" in
      PING) echo PONG ;;
      DBSIZE) if [ "$host" = "${nonempty:-}" ]; then echo 1; else echo 0; fi ;;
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
          echo "fresh $host:6379@16379 myself,master - 0 0 0 connected"
          return
        fi
        local marker="" assigned=""
        if [ -f "$sandbox/$host.mark" ]; then marker=$(cat "$sandbox/$host.mark"); fi
        if [ -f "$sandbox/assigned" ]; then assigned=1; fi
        awk -v me="$host" -v marker="$marker" -v failed="${failed:-}" -v assigned="$assigned" \
            -v link="${disconnected:-}" -v skew="${skew:-}" '
          {
            flags=($2==me ? "myself," : "") ($4=="-" ? "master" : "slave")
            if ($1==failed) flags=flags ",fail?"
            state=($1==link && $2!=me ? "disconnected" : "connected")
            printf "%s 10.0.0.%s:6379@16379,%s %s %s 0 0 9 %s", $1, NR, $2, flags, $4, state
            # Every local view covers all slots, but B and C disagree about 8192.
            end=start+$3-1
            if (skew && ((me=="b-0.h" && skew=="gap") || (me=="c-0.h" && skew=="overlap"))) {
              if ($1=="b") end--
              if ($1=="c") start++
            }
            if ($3>0) {
              if (assigned && $1=="a") printf " 0-16 18-%d",end
              else printf " %d-%d",start,end
              if (assigned && $1=="b") printf " 17"
            }
            if ($2==me && marker!="") printf " %s", marker
            start=end+1
            print ""
          }' "$db" ;;
      "CLUSTER COUNTKEYSINSLOT "*)
        [ "$host" != "${unreadable_count:-}" ] || return 1
        if [ -s "$sandbox/$host.keys" ]; then
          head -1 "$sandbox/$host.keys"
          if [ "$(wc -l < "$sandbox/$host.keys")" -gt 1 ]; then
            tail -n +2 "$sandbox/$host.keys" > "$sandbox/next"
            mv "$sandbox/next" "$sandbox/$host.keys"
          fi
        else echo 0; fi ;;
      "CLUSTER SETSLOT "*)
        echo "$host $*" >> "$changes"
        [ "$host" != "${reject:-}" ] || return 1
        case "$4" in
          IMPORTING) echo "[$3-<-$5]" > "$sandbox/$host.mark" ;;
          MIGRATING) echo "[$3->-$5]" > "$sandbox/$host.mark" ;;
          STABLE|NODE)
            if [ "$4" = NODE ] && [ "$host" = b-0.h ]; then touch "$sandbox/assigned"; fi
            [ -n "${stale:-}" ] || rm -f "$sandbox/${host%-*}"-*.mark
            if [ "$4" = NODE ] && [ "$host" = a-0.h ] && [ -n "${source_reply:-}" ]; then
              echo "$source_reply"
              return
            fi ;;
        esac
        echo OK ;;
      "CLUSTER RESET HARD")
        echo "reset $host" >> "$changes"
        [ "$host" = "${stuck_reset:-}" ] || rm -f "$sandbox/partial.$host"
        echo OK ;;
      "CLUSTER FORGET "*)
        echo "forget $host $3" >> "$changes"
        awk -v id="$3" '$1!=id' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
        echo OK ;;
      "CLUSTER REPLICATE "*)
        echo "replicate $host $3" >> "$changes"
        awk -v h="$host" -v p="$3" '$2==h {$4=p} {print}' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
        echo OK ;;
      *) echo "unexpected command on $host: $*" >&2; return 1 ;;
    esac
  }

  cluster_cli() {
    local host parent from to count
    case "$1" in
      create)
        echo "$*" >> "$changes"
        printf 'a a-0.h 5461 -\nb b-0.h 5462 -\nc c-0.h 5461 -\n' > "$db" ;;
      add-node)
        host="${2%:*}"
        parent=-
        if [[ "$*" == *"--cluster-master-id "* ]]; then parent="${!#}"; fi
        echo "add $host $parent" >> "$changes"
        printf '%s %s 0 %s\n' "${host%%.*}" "$host" "$parent" >> "$db"
        [ -z "${stop_after_add:-}" ] || return 1 ;;
      reshard)
        echo "$2" >> "$sandbox/via"
        shift 2
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --cluster-from) from=$2; shift ;;
            --cluster-to) to=$2; shift ;;
            --cluster-slots) count=$2; shift ;;
            --cluster-yes) ;;
            *) return 1 ;;
          esac
          shift
        done
        echo "move $from $to $count" >> "$changes"
        if [ -n "${slow:-}" ]; then sleep 1; fi
        [ "$count" -le 128 ] || return 1
        [ -z "${drain_stuck:-}" ] || return 0
        [ -z "${interrupt:-}" ] || count=3
        awk -v f="$from" -v t="$to" -v n="$count" '
          $1==f {$3-=n}
          $1==t {$3+=n}
          {print}' "$db" > "$db.tmp" && mv "$db.tmp" "$db"
        if [ -n "${interrupt:-}" ]; then mark_pair; echo 1 > "$sandbox/a-0.h.keys"; return 1; fi ;;
      *) echo "unexpected cluster command: $*" >&2; return 1 ;;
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
    The contents of file "$changes" should include "add a-1.h a"
    The contents of file "$changes" should not include "b-1.h"
    The contents of file "$changes" should not include "move"
  End

  It "does not depend on the order of current or combined FQDN lists"
    ALL_SHARDS_POD_FQDN_MAP="b=b-0.h;c=c-0.h;a=a-0.h,a-1.h"
    CURRENT_SHARD_POD_FQDN_LIST="a-1.h,a-0.h"
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq "add a-1.h a"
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
    The contents of file "$changes" should include "add 0-0.h"
  End

  It "accepts a completed shard after switchover while later shards still await slots"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    printf 'a a-0.h 0 ar\nar a-1.h 5461 -\nb b-0.h 5462 -\nc c-0.h 5461 -\n' > "$db"
    add_shard d
    select_shard a
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq ""
  End

  It "expands against the actual owner after a nonzero ordinal took over"
    ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
    printf 'a a-0.h 0 ar\nar a-1.h 5461 -\nb b-0.h 5462 -\nc c-0.h 5461 -\n' > "$db"
    add_shard d
    When call post_provision
    The status should be success
    The contents of file "$changes" should include "move ar d-0 128"
    The contents of file "$changes" should not include "move a d-0"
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
      grep -q '^d-0 d-0.h 3 -$' "$db" || return 1
      select_shard e
      post_provision && return 1
      grep -q '^add e-' "$changes" && return 1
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
    The contents of file "$changes" should not include "replicate"
    The contents of file "$changes" should include "add e-2.h e-0"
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

  It "continues after add-node committed, then resharding was interrupted"
    add_shard d ,d-1.h
    resume() {
      stop_after_add=1
      post_provision && return 1
      unset stop_after_add
      interrupt=1
      post_provision && return 1
      unset interrupt
      post_provision && post_provision
    }
    When call resume
    The status should be success
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should include "add d-0.h -
move b d-0 128
a-0.h CLUSTER SETSLOT 17 STABLE
b-0.h CLUSTER SETSLOT 17 STABLE
move a d-0 128"
    The contents of file "$changes" should include "move b d-0 83
add d-1.h d-0"
    The contents of file "$db" should include "d-0 d-0.h 4096 -"
  End

  It "repairs open slots before add-node and defers on failure"
    add_shard d
    mark_pair
    reject=b-0.h
    When call post_provision
    The status should be failure
    The stderr should include "phase=open-fix retry_safe=yes"
    The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 17 NODE b"
  End

  It "repairs open slots on removal before checking the drain"
    add_shard d
    post_provision
    : > "$changes"
    mark_pair
    reject=b-0.h
    When call shard_remove
    The status should be failure
    The stderr should include "phase=open-fix retry_safe=yes"
    The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 17 NODE b"
  End

  It "requires a readable remaining node table before any reset or forget"
    add_shard d
    post_provision
    : > "$changes"
    broken_view=b-0.h
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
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
      printf 'a a-0.h 4097 -\nb b-0.h 4096 -\nc c-0.h 4096 -\nd-0 d-0.h 4095 -\n' > "$db"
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
    The contents of file "$changes" should not include "rebalance"
    The contents of file "$changes" should not include " 0"
  End

  It "skips zero deltas and excludes its own partially filled master from donors"
    add_shard d
    printf 'a a-0.h 4096 -\nb b-0.h 4097 -\nc c-0.h 4096 -\nd-0 d-0.h 4095 -\n' > "$db"
    When call post_provision
    The status should be success
    The contents of file "$changes" should eq "move b d-0 1"
  End

  It "requires a positive zero-slot observation before deleting a shard"
    add_shard d
    post_provision
    : > "$changes"
    drain_stuck=1
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should include "move d-0 a 128"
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
    The contents of file "$sandbox/via" should include "a-1.h:6379"
    The contents of file "$changes" should include "move d-0 a 128
move d-0 b 128
move d-0 c 128"
    The contents of file "$changes" should include "forget c-0.h d-0"
    The contents of file "$changes" should include "move a d-0 86"
  End

  Context "recovery before joining or draining"
    recovery_env() {
      ALL_SHARDS_POD_FQDN_MAP="c=c-0.h;a=a-0.h,a-1.h;b=b-0.h"
      echo "ar a-1.h 0 a" >> "$db"
      add_shard d ,d-1.h
      echo '[17->-b]' > "$sandbox/a-1.h.mark"
    }
    Before "recovery_env"

    repair() { repair_open_slots a-0.h "$(load_roster)"; }

    It "handles the sole marker on a disconnected replica and finalizes T before X and peers"
      disconnected="ar"
      echo 2 > "$sandbox/b-0.h.keys"
      When call repair
      The status should be success
      The contents of file "$changes" should eq "a-0.h CLUSTER SETSLOT 17 MIGRATING b
b-0.h CLUSTER SETSLOT 17 IMPORTING a
b-0.h CLUSTER SETSLOT 17 NODE b
a-0.h CLUSTER SETSLOT 17 NODE b
c-0.h CLUSTER SETSLOT 17 NODE b"
    End

    It "reads an unflagged disconnected replica before touching a primary"
      disconnected="ar"
      broken_view=a-1.h
      mark_pair
      When call repair
      The status should be failure
      The stderr should include "phase=open-read retry_safe=yes detail=a-1.h"
      The contents of file "$changes" should eq ""
    End

    Context "coverage from the primaries themselves"
      Parameters
        gap
        overlap
      End
      It "refuses coverage with $1 even when each complete view agrees on slot 17"
        skew=$1
        printf 'a a-0.h 4096 -\nb b-0.h 4097 -\nc c-0.h 8191 -\nar a-1.h 0 a\n' > "$db"
        When call repair
        The status should be failure
        The stderr should include "phase=open-view retry_safe=yes"
        The contents of file "$changes" should eq ""
      End
    End

    It "never changes ownership if X acquired a key before MIGRATING"
      printf '0\n1\n' > "$sandbox/a-0.h.keys"
      When call repair
      The status should be failure
      The stderr should include "phase=open-confirm retry_safe=yes"
      The contents of file "$changes" should eq "a-0.h CLUSTER SETSLOT 17 MIGRATING b
b-0.h CLUSTER SETSLOT 17 IMPORTING a"
    End

    Context "final source acknowledgement"
      Parameters
        'NOREPLICAS not enough replicas'
        'UNBLOCKED role changed'
        masters
        primaries
      End
      It "still checks convergence after $1 on X"
        case "$1" in
          masters|primaries) source_reply="ERR Please use SETSLOT only with $1." ;;
          *) source_reply=$1 ;;
        esac
        mark_pair
        When call repair
        The status should be success
        The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 17 NODE b
a-0.h CLUSTER SETSLOT 17 NODE b
c-0.h CLUSTER SETSLOT 17 NODE b"
      End
    End

    It "stops on any other error from X without echoing raw data"
      mark_pair
      source_reply='ERR private-item'
      When call repair
      The status should be failure
      The stderr should include "phase=open-fix retry_safe=yes"
      The stderr should not include "private-item"
      The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 17 NODE b
a-0.h CLUSTER SETSLOT 17 NODE b"
    End

    It "closes only X when only its replica has a marker and X has keys"
      echo 2 > "$sandbox/a-0.h.keys"
      When call repair
      The status should be success
      The contents of file "$changes" should eq "a-0.h CLUSTER SETSLOT 17 STABLE"
    End

    Context "split keys"
      Parameters
        1
        2
        3
      End
      It "does not write with nx=2 and nt=$1"
        echo 2 > "$sandbox/a-0.h.keys"
        echo "$1" > "$sandbox/b-0.h.keys"
        When call repair
        The status should be failure
        The stderr should include "phase=open-split retry_safe=no"
        The stderr should include "k=17 O=a X=a T=b"
        The stderr should include "nx=2 nt=$1"
        The contents of file "$changes" should eq ""
      End
    End

    Context "ASK racing with closure"
      Parameters
        before
        after-X
        after-T
      End
      It "stops at the first positive count on T ($1)"
        mark_pair
        echo 1 > "$sandbox/a-0.h.keys"
        expected=""
        case "$1" in
          before) printf '0\n1\n' > "$sandbox/b-0.h.keys" ;;
          after-X) printf '0\n0\n1\n' > "$sandbox/b-0.h.keys"
                  expected="a-0.h CLUSTER SETSLOT 17 STABLE" ;;
          after-T) printf '0\n0\n0\n1\n' > "$sandbox/b-0.h.keys"
                  expected="a-0.h CLUSTER SETSLOT 17 STABLE
b-0.h CLUSTER SETSLOT 17 STABLE" ;;
        esac
        When call repair
        The status should be failure
        The stderr should include "phase=open-split retry_safe=no"
        The stderr should include "nx=1 nt=1"
        The contents of file "$changes" should eq "$expected"
      End
    End

    It "only sends STABLE on the importing side when T owns the slot"
      rm "$sandbox/a-1.h.mark"
      echo '[5500-<-a]' > "$sandbox/b-0.h.mark"
      VALKEY_CLUSTER_SOFT_DEADLINE=0
      When call post_provision
      The status should be failure
      The stderr should include "phase=progress"
      The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 5500 STABLE
add d-0.h -"
    End

    It "refuses an unreadable joined pod before add-node"
      broken_view=c-0.h
      When call post_provision
      The status should be failure
      The stderr should include "phase=open-read retry_safe=yes detail=c-0.h"
      The contents of file "$changes" should eq ""
    End

    It "fills only the missing importing marker"
      echo '[17->-b]' > "$sandbox/a-0.h.mark"
      stale=1
      When call post_provision
      The status should be failure
      The stderr should include "phase=open-confirm retry_safe=yes"
      The contents of file "$changes" should eq "b-0.h CLUSTER SETSLOT 17 IMPORTING a
b-0.h CLUSTER SETSLOT 17 NODE b
a-0.h CLUSTER SETSLOT 17 NODE b
c-0.h CLUSTER SETSLOT 17 NODE b"
    End

    It "classifies a rejected marker command without calling fix"
      reject=a-0.h
      When call post_provision
      The status should be failure
      The stderr should include "phase=open-fix retry_safe=yes"
      The contents of file "$changes" should not include "fix"
    End

    It "contains no broad cluster repair or automatic confirmation input"
      When call grep -En 'cluster_cli[[:space:]]+fix|--cluster[[:space:]]+fix|<<<[[:space:]]*yes' ../cluster-scripts/*.sh
      The status should eq 1
      The output should eq ""
    End

    Context "ambiguous evidence"
      Parameters
        unreadable open-read yes
        unknown open-unknown no
        gap open-view yes
        multiple open-unknown no
        pair open-unknown no
        malformed open-unknown no
        owner open-unknown no
        target open-unknown no
        same open-unknown no
        unhealthy open-view yes
        extra open-unknown no
        count open-read yes
        nonzero open-unknown no
        lost open-read yes
      End
      It "refuses writes for $1"
        case "$1" in
          unreadable) broken_view=a-1.h ;;
          unknown) echo "foreign f-0.h 0 -" >> "$db" ;;
          gap) printf 'a a-0.h 5460 -\nb b-0.h 5462 -\nc c-0.h 5461 -\nar a-1.h 0 a\n' > "$db" ;;
          multiple) echo '[18-<-a]' > "$sandbox/b-0.h.mark" ;;
          pair) echo '[17-<-c]' > "$sandbox/b-0.h.mark" ;;
          malformed) echo '[17-x-b]' > "$sandbox/a-1.h.mark" ;;
          owner) echo '[15000->-b]' > "$sandbox/a-1.h.mark" ;;
          target) echo '[17->-unknown]' > "$sandbox/a-1.h.mark" ;;
          same) echo '[17->-a]' > "$sandbox/a-1.h.mark" ;;
          unhealthy) failed=b ;;
          extra) echo 1 > "$sandbox/c-0.h.keys" ;;
          count) unreadable_count=c-0.h ;;
          nonzero|lost)
            echo '[5500->-b]' > "$sandbox/a-1.h.mark"
            if [ "$1" = lost ]; then unreadable_count=a-0.h; else echo 1 > "$sandbox/a-0.h.keys"; fi ;;
        esac
        When call shard_remove
        The status should be failure
        The stderr should include "phase=$2 retry_safe=$3"
        The contents of file "$changes" should eq ""
      End
    End
  End

  It "applies the shared deadline to the first batch too"
    add_shard d
    printf 'a a-0.h 4097 -\nb b-0.h 4097 -\nc c-0.h 4096 -\nd-0 d-0.h 4094 -\n' > "$db"
    VALKEY_CLUSTER_SOFT_DEADLINE=0
    When call post_provision
    The status should be failure
    The stderr should include "phase=progress retry_safe=yes detail=remaining=2"
    The contents of file "$changes" should eq ""
  End

  It "rejects fewer than three remaining owners without donating to an empty master"
    add_shard d
    printf 'a a-0.h 5461 -\nb b-0.h 5462 -\nc c-0.h 0 -\nd-0 d-0.h 5461 -\n' > "$db"
    When call shard_remove
    The status should be failure
    The stderr should include "retry_safe=yes"
    The contents of file "$changes" should eq ""
  End

  It "drains the largest deficit first, never refilling another empty shard"
    add_shard e
    add_shard d
    printf 'a a-0.h 5460 -\nb b-0.h 5459 -\nc c-0.h 5460 -\nd-0 d-0.h 5 -\ne e-0.h 0 -\n' > "$db"
    When call shard_remove
    The status should be success
    The contents of file "$changes" should include "move d-0 a 2
move d-0 b 2
move d-0 c 1"
    The contents of file "$changes" should not include "move d-0 e"
  End

  It "reports total remaining across donors when a batch uses up the budget"
    run_donors() {
      local deadline via=a-0.h slow=1 view
      view=$(read_view "$via")
      deadline=$((SECONDS+1))
      reshard_to_master "$via" "$view" d-0 4094
    }
    add_shard d
    printf 'a a-0.h 4097 -\nb b-0.h 4097 -\nc c-0.h 4096 -\nd-0 d-0.h 4094 -\n' > "$db"
    When call run_donors
    The status should be failure
    The stderr should include "phase=progress retry_safe=yes detail=remaining=1"
    The contents of file "$changes" should eq "move a d-0 1"
  End

  It "applies one deadline across removal receivers"
    run_drain() {
      local deadline slow=1 view
      view=$(read_view a-0.h)
      deadline=$((SECONDS+1))
      drain_master a-0.h "$view" d-0 5
    }
    add_shard d
    printf 'a a-0.h 5460 -\nb b-0.h 5459 -\nc c-0.h 5460 -\nd-0 d-0.h 5 -\n' > "$db"
    When call run_drain
    The status should be failure
    The stderr should include "phase=progress retry_safe=yes detail=remaining=3"
    The contents of file "$changes" should eq "move d-0 a 2"
  End
End
