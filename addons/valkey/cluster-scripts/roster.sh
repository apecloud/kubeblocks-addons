#!/bin/bash

# Parse the public combined-variable contract:
#   shard-name=fqdn1,fqdn2;other-shard=fqdn3,fqdn4
# Output is sorted "shard-name fqdn1,fqdn2" records.
parse_shard_fqdn_map() {
  local raw="${ALL_SHARDS_POD_FQDN_MAP:-}" entry shard fqdns
  local expected_raw="${ALL_SHARDS_COMPONENT_SHORT_NAMES:-}" expected_entry expected_shard
  local expected="|" seen="|" seen_fqdns="|" output="" fqdn
  local expected_count=0 map_count=0
  local entries=() expected_entries=() _fqdns=()

  if [ -z "${raw}" ]; then
    classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP is empty (roster unknown)"
    return 1
  fi
  if [ -z "${expected_raw}" ]; then
    classify shard-roster no "ALL_SHARDS_COMPONENT_SHORT_NAMES is empty (roster identity unknown)"
    return 1
  fi
  if [[ "$expected_raw" == *, ]]; then
    classify shard-roster no "empty entry in ALL_SHARDS_COMPONENT_SHORT_NAMES"
    return 1
  fi
  IFS=',' read -ra expected_entries <<< "${expected_raw}"
  for expected_entry in "${expected_entries[@]}"; do
    case "${expected_entry}" in
      *:*) expected_shard="${expected_entry%%:*}" ;;
      *)
        classify shard-roster no "malformed ALL_SHARDS_COMPONENT_SHORT_NAMES entry '${expected_entry}'"
        return 1 ;;
    esac
    if [ -z "${expected_shard}" ]; then
      classify shard-roster no "empty shard key in ALL_SHARDS_COMPONENT_SHORT_NAMES"
      return 1
    fi
    case "${expected}" in
      *"|${expected_shard}|"*)
        classify shard-roster no "duplicate shard ${expected_shard} in ALL_SHARDS_COMPONENT_SHORT_NAMES"
        return 1 ;;
    esac
    expected="${expected}${expected_shard}|"
    expected_count=$((expected_count + 1))
  done
  case "${raw}" in
    ';'*|*';'|*';;'*)
      classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP has an empty shard entry"
      return 1 ;;
  esac
  IFS=';' read -ra entries <<< "${raw}"
  for entry in "${entries[@]}"; do
    case "${entry}" in
      *=*) ;;
      *)
        classify shard-roster no "malformed ALL_SHARDS_POD_FQDN_MAP entry '${entry}'"
        return 1 ;;
    esac
    shard="${entry%%=*}"
    fqdns="${entry#*=}"
    if ! [[ $shard =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
      classify shard-roster no "invalid shard name '${shard}' in ALL_SHARDS_POD_FQDN_MAP"
      return 1
    fi
    case "${fqdns}" in
      ''|*=*|','*|*','|*',,'*)
        classify shard-roster no "shard ${shard} has an invalid or empty FQDN list"
        return 1 ;;
    esac
    case "${seen}" in
      *"|${shard}|"*)
        classify shard-roster no "duplicate shard ${shard} in ALL_SHARDS_POD_FQDN_MAP"
        return 1 ;;
    esac
    case "${expected}" in
      *"|${shard}|"*) ;;
      *)
        classify shard-roster no "unexpected shard ${shard} in ALL_SHARDS_POD_FQDN_MAP"
        return 1 ;;
    esac
    seen="${seen}${shard}|"
    map_count=$((map_count + 1))
    IFS=',' read -ra _fqdns <<< "${fqdns}"
    for fqdn in "${_fqdns[@]}"; do
      if ! [[ $fqdn =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]]; then
        classify shard-roster no "shard ${shard} has malformed FQDN '${fqdn}'"
        return 1
      fi
      case "${seen_fqdns}" in
        *"|${fqdn}|"*)
          classify shard-roster no "duplicate FQDN ${fqdn} in ALL_SHARDS_POD_FQDN_MAP"
          return 1 ;;
      esac
      seen_fqdns="${seen_fqdns}${fqdn}|"
    done
    output="${output}${shard} ${fqdns}"$'\n'
  done
  if [ "${map_count}" -ne "${expected_count}" ]; then
    classify shard-roster no "ALL_SHARDS_POD_FQDN_MAP is incomplete: expected ${expected_count} shards, got ${map_count}"
    return 1
  fi
  printf '%s' "${output}" | LC_ALL=C sort
}

# Shared by the three membership actions. Handle the CLI status before
# parsing stdout, including the case where a broken connection returned
# only the beginning of a topology.
classify() {
  printf 'action=%s phase=%s retry_safe=%s detail=%s\n' "${action:-cluster}" "$1" "$2" "$3" >&2
  return 1
}

# Prefix the process directly. Using "env NAME=value" would expose the
# assignment in env's own argv. Never trace credential expansion.
command_on() {
  local endpoint=$1
  shift
  set +x
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] || return 1
  VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" timeout 5 valkey-cli --raw --no-auth-warning \
    -h "$endpoint" -p "$SERVICE_PORT" "$@" 2>/dev/null
}

# Only fix/reshard callers capture the combined stream. It can contain
# credentials and key names, so never print it directly or trace the caller.
cluster_cli() {
  set +x
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] || return 1
  case "$1" in
    fix|reshard) VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" valkey-cli --no-auth-warning --cluster "$@" 2>&1 ;;
    *) VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" valkey-cli --no-auth-warning --cluster "$@" 2>/dev/null ;;
  esac
}

cli_diagnostic() {
  set +x
  LC_ALL=C VALKEYCLI_AUTH="${VALKEY_DEFAULT_PASSWORD:-}" awk '
    # CLI can print unescaped, multiline key names after the conflict header.
    /^[[:space:]]*Keys\(s\):/ {exit}
    /^\[ERR\]|^\*\*\*/ {line=$0}
    END {
      secret=ENVIRON["VALKEYCLI_AUTH"]
      if (length(secret) && (pos=index(line,secret))) line=substr(line,1,pos-1) "[redacted]"
      sub(/[Kk][Ee][Yy].*/, "[redacted]", line)
      gsub(/[[:cntrl:]]/, " ", line)
      print substr(line,1,200)
    }'
}

migration_deadline() {
  local budget=${VALKEY_CLUSTER_SOFT_DEADLINE:-20}
  if ! [[ "$budget" =~ ^([0-9]|[12][0-9])$ ]]; then
    classify env-contract no "soft deadline must be below 30 seconds"
    return 1
  fi
  deadline=$((SECONDS+budget))
}

# via and deadline belong to the action. remaining is the caller's total
# outstanding slot count, including subsequent donors/receivers.
move_slots_bounded() {
  set +x
  local from=$1 to=$2 count=$3 batch result
  while (( count > 0 )); do
    if (( SECONDS >= deadline )); then
      classify progress yes "remaining=$remaining"
      return 1
    fi
    batch=$count
    if (( batch > 128 )); then batch=128; fi
    if ! result=$(cluster_cli reshard "$via:$SERVICE_PORT" --cluster-from "$from" \
        --cluster-to "$to" --cluster-slots "$batch" --cluster-yes 2>&1); then
      classify reshard yes "moving $batch slots from $from to $to $(cli_diagnostic <<< "$result")"
      return 1
    fi
    count=$((count-batch))
    remaining=$((remaining-batch))
  done
}

command_ok() {
  local reply
  reply=$(command_on "$@") && [[ "${reply%$'\r'}" == OK ]]
}

host_resolves() {
  command -v getent >/dev/null 2>&1 || return 0
  getent hosts "$1" >/dev/null 2>&1
}

# Return state, assigned slots and known nodes together from a single view.
cluster_info() {
  local response key value state="" assigned="" known=""
  response=$(command_on "$1" CLUSTER INFO) || return 1
  while IFS=: read -r key value; do
    case "$key" in
      cluster_state) state=${value%$'\r'} ;;
      cluster_slots_assigned) assigned=${value%$'\r'} ;;
      cluster_known_nodes) known=${value%$'\r'} ;;
    esac
  done <<< "$response"
  [[ $state == ok || $state == fail ]] && [[ $assigned =~ ^[0-9]{1,5}$ ]] &&
    [[ $known =~ ^[1-9][0-9]*$ ]] && [ "$assigned" -le 16384 ] || return 1
  printf '%s %s %s\n' "$state" "$assigned" "$known"
}

# Normalize CLUSTER NODES to whitespace-separated fields:
# id, announced hostname, role, parent, owned slots, healthy, myself, open.
# FQDN equality must be exact. An IP address may contain colons and the
# hostname may be followed by auxiliary fields in newer engines.
read_view() {
  local response
  response=$(command_on "$1" CLUSTER NODES) || return 1
  LC_ALL=C awk -v complete="${2:-}" '
    function flag(name) { return index("," $3 ",", "," name ",") > 0 }
    { sub(/\r$/, "") }
    NF == 0 { next }
    NF < 8 || seen[$1]++ || $7 !~ /^[0-9]+$/ || $8 !~ /^(dis)?connected$/ { exit 1 }
    {
      split($2, addr, ",")
      host=addr[2]
      if (!host) { host=addr[1]; sub(/:[0-9]+@.*/, "", host) }
      if (!host || (flag("noaddr") && !addr[2] && host ~ /^[0-9.:]+$/)) host="-"
      me=flag("myself")
      selves+=me
      role=flag("master") ? "master" : (flag("slave") ? "slave" : "unknown")
      if (flag("master") && flag("slave")) exit 1
      if (role=="unknown" && !flag("handshake") && !flag("noaddr")) exit 1
      healthy=($8=="connected" && !flag("fail") && !flag("fail?") && !flag("handshake") && !flag("noaddr"))
      slots=0
      open=0
      for (i=9; i<=NF; i++) {
        if ($i ~ /^\[.*\]$/) { open=1; continue }
        if ($i !~ /^[0-9]+(-[0-9]+)?$/) exit 1
        n=split($i, bounds, "-")
        start=bounds[1]+0
        last=bounds[n]+0
        if (start > last || last > 16383) exit 1
        # Destructive cleanup requires exact coverage. Counting alone
        # would miss a duplicate range accompanied by a gap.
        if (complete=="complete") {
          for (slot=start;slot<=last;slot++) if (occupied[slot]++) exit 1
        }
        slots+=last-start+1
      }
      if (slots>16384 || (slots && role!="master")) exit 1
      printf "%s %s %s %s %d %d %d %d", $1, host, role, $4, slots, healthy, me, open
      if (complete=="snapshot") for (i=9;i<=NF;i++) printf " %s",$i
      print ""
    }
    END { if (selves != 1) exit 1 }
  ' <<< "$response"
}

# A marker is local to the reporting node (including a replica). Read
# CLUSTER NODES once per joined pod and retain the ranges from that same
# snapshot for the later owner check. Never probe a queued, unjoined pod.
read_markers() {
  local via=$1 roster=$2 confirm=${3:-} view id host role parent slots healthy
  local joined hosts="" seen="," snapshots="" row
  joined=$(read_view "$via" snapshot) || { classify open-read yes "$via"; return 1; }
  check_replica_shards "$joined" || return 1
  while read -r _ row; do hosts="$hosts,$row"; done <<< "$roster"
  while read -r id host role parent slots healthy _; do
    if [ "$healthy" != 1 ]; then
      if (( slots )); then classify open-view yes "unhealthy owner $id"; return 1; fi
      continue
    fi
    if [[ "$hosts," != *",$host,"* || "$seen" == *",$host,"* ]]; then
      classify open-unknown no "unmapped or ambiguous identity $id $host"
      return 1
    fi
    seen="$seen$host,"
    if [ "$host" = "$via" ]; then
      view=$joined
    else
      view=$(read_view "$host" snapshot) || { classify open-read yes "$host"; return 1; }
    fi
    snapshots+="@ $id $host $role $parent"$'\n'"$view"$'\n'
  done <<< "$joined"
  LC_ALL=C awk -v via="$via" -v k="$confirm" '
    function fail(reason, transient) {
      print "error", (transient ? "view" : "unknown"), reason
      exit
    }
    $1=="@" {
      node=$2; host[node]=$3; role[node]=$4; parent[node]=$5
      if ($3==via) observer=node
      next
    }
    NF {
      if ($7 && ($1!=node || $2!=host[node] || $3!=role[node] || $4!=parent[node] || !$6))
        mismatch=host[node]
      if ($6 && $3=="master") primaryHost[node,$1]=$2
      if (!$6 && $3=="master") {
        if ($5) unavailable=$1
        else unhealthy=$1
      }
      for (i=9;i<=NF;i++) {
        if (substr($i,1,1)=="[") {
          if (!$7) continue
          if ($i !~ /^\[[0-9]+-[<>]-[a-zA-Z0-9.-]+\]$/) {bad=1; continue}
          marks=marks host[node] ":" $i ","
          split(substr($i,2,length($i)-2),a,/-[<>]-/)
          if ((k!="" && k!=a[1]) || a[1]+0>16383) bad=1
          k=a[1]
          primary=($3=="master" ? node : $4)
          if (index($i,"->-")) {src=primary; dst=a[2]; migrating[node]=1; migrating_side=1}
          else {src=a[2]; dst=primary; importing[node]=1; importing_side=1}
          if (x!="" && (x!=src || t!=dst)) bad=1
          x=src; t=dst
        } else {
          n=split($i,b,"-")
          first[++ranges]=b[1]+0; last[ranges]=b[n]+0
          reporter[ranges]=node; holder[ranges]=$1
          if (node==observer) {
            for (j=first[ranges];j<=last[ranges];j++) if (occupied[j]++) overlap=1
            total+=last[ranges]-first[ranges]+1
          }
        }
      }
    }
    END {
      if (!observer || mismatch) fail("identity mismatch " mismatch,1)
      if (unavailable) fail("unhealthy owner " unavailable,1)
      if (overlap || total!=16384) fail("invalid coverage " total " markers=" marks,!marks)
      if (bad) fail("inconsistent markers " marks)
      if (k=="") exit
      for (i=1;i<=ranges;i++) {
        if (first[i]<=k && last[i]>=k) {
          node=reporter[i]
          if (role[node]!="master") continue
          if (owners[node]++ || (o!="" && o!=holder[i])) fail("owner disagreement k=" k " markers=" marks,1)
          o=holder[i]
        }
      }
      for (node in role)
        if (role[node]=="master" && !owners[node]) fail("missing owner k=" k,1)
      if (!marks) {print k,o; exit}
      detail="k=" k " O=" o " X=" x " T=" t " markers=" marks
      if (x==t || role[x]!="master" || role[t]!="master" || (o!=x && o!=t)) fail(detail)
      if (o==x && unhealthy) fail(detail " unhealthy master=" unhealthy)
      # fix starts from X. Its healthy masters must be precisely the
      # masters whose key counts we are about to verify.
      for (node in role) if (role[node]=="master") {
        if (o==x && primaryHost[x,node]!=host[node]) fail(detail " missing master " node,1)
        masters=masters " " host[node]
      }
      if (o==x) for (entry in primaryHost) {
        split(entry,parts,SUBSEP)
        if (parts[1]==x && role[parts[2]]!="master") fail(detail " unknown master " parts[2])
      }
      print k,o,x,t,host[x],host[t],migrating[x]+0,importing[t]+0,migrating_side+0,importing_side+0,marks masters
    }' <<< "$snapshots" || classify open-read yes "cannot parse views via $via"
}

# Valkey 9 fix can reassign the slot before MIGRATE reports BUSYKEY.
# Compare only the CLI's escaped, numbered bulk strings. Raw key bytes
# never enter a shell variable, an argument or a diagnostic.
slot_key_overlap() {
  local source=$1 target=$2 k=$3 nx=$4 nt=$5
  set -o pipefail
  {
    command_on "$source" --no-raw CLUSTER GETKEYSINSLOT "$k" "$nx" || return 1
    echo "@"
    command_on "$target" --no-raw CLUSTER GETKEYSINSLOT "$k" "$nt" || return 1
  } | LC_ALL=C awk -v nx="$nx" -v nt="$nt" '
    $0=="@" {target=1; next}
    !sub(/^ *[0-9]+\) /,"") || !/^".*"$/ {exit 1}
    !target {keys[$0]=1; x++; next}
    {t++; if ($0 in keys) busy=1}
    END {if (x!=nx || t!=nt) exit 1; print busy+0}'
}

# Compare actual replication edges to KubeBlocks membership, regardless
# of ordinal. A promoted replica and the former primary still share a shard.
# A missing node, or a new master with no parent, is not proof of migration.
check_replica_shards() {
  local topology=$1 only="${2:-}" conflict
  conflict=$(awk -v map="${ALL_SHARDS_POD_FQDN_MAP:-}" -v only="$only" \
    -v current="$CURRENT_SHARD_POD_FQDN_LIST" -v name="$CURRENT_SHARD_COMPONENT_SHORT_NAME" '
    BEGIN {
      n=split(map, entries, ";")
      for (i=1;i<=n;i++) {
        split(entries[i], pair, "=")
        m=split(pair[2], pods, ",")
        for (j=1;j<=m;j++) shard[pods[j]]=pair[1]
      }
      # An action can include a new ordinal before the combined map does.
      n=split(current, pods, ",")
      for (i=1;i<=n;i++) shard[pods[i]]=name
    }
    $3=="master" {master[$1]=$2}
    $3=="slave" && (!only || $2==only) {parent[$2]=$4}
    END {
      for (replica in parent) {
        host=master[parent[replica]]
        if ((replica in shard) && (host in shard) && shard[replica]!=shard[host]) {
          print replica " in " shard[replica] " replicates " host " in " shard[host]
          break
        }
      }
    }' <<< "$topology") || { classify binding-view yes "cannot inspect shard bindings"; return 1; }
  if [ -n "$conflict" ]; then
    classify cross-shard no "$conflict"
    return 1
  fi
}

# Select exactly one healthy, connected in-shard master. Only a new shard
# awaiting its first slots may pass "empty" as the third argument.
shard_master() {
  awk -v pods=",$2," -v allow_empty="${3:-}" '
    index(pods, "," $2 ",") && $3=="master" && ($5>0 || allow_empty=="empty") {
      count++
      if ($6) owner=$1 " " $2 " " $5
    }
    END { if (count!=1 || !owner) exit 1; print owner }
  ' <<< "$1"
}

replica_bound() {
  awk -v host="$2" -v parent="$3" '
    $2==host {count++; valid=($3=="slave" && $4==parent && $6)}
    END {exit !(count==1 && valid)}
  ' <<< "$1"
}

# A failed add-node may have completed MEET. Repair the binding in place
# after first proving the target is reachable, healthy and slotless.
attach_replica() {
  local via=$1 target=$2 master_id=$3 topology own
  topology=$(read_view "$via") || { classify join-view yes "$via is unreadable"; return 1; }
  if ! awk -v host="$target" '$2==host {seen=1} END{exit !seen}' <<< "$topology"; then
    cluster_cli add-node "$target:$SERVICE_PORT" "$via:$SERVICE_PORT" \
      --cluster-slave --cluster-master-id "$master_id" >/dev/null 2>&1 || true
    topology=$(read_view "$via") || { classify join-view yes "cannot verify $target"; return 1; }
  fi
  check_replica_shards "$topology" "$target" || return 1
  if replica_bound "$topology" "$target" "$master_id"; then return 0; fi
  own=$(read_view "$target") || { classify join-view yes "$target is unreadable"; return 1; }
  check_replica_shards "$own" "$target" || return 1
  if ! awk -v host="$target" '$2==host {n++; ok=($5==0 && $6 && !$8)} END{exit !(n==1 && ok)}' <<< "$topology" ||
     ! awk -v id="$master_id" '
       $7 {safe=($5==0 && $6 && !$8)}
       $1==id {found=($3=="master" && $5>0 && $6)}
       END {exit !(safe && found)}' <<< "$own"; then
    classify join-repair yes "cannot prove safe replica binding of $target to $master_id"
    return 1
  fi
  command_ok "$target" CLUSTER REPLICATE "$master_id" || {
    classify join-replicate yes "REPLICATE rejected by $target"
    return 1
  }
  if ! topology=$(read_view "$via") || ! replica_bound "$topology" "$target" "$master_id"; then
    classify join-confirm yes "binding of $target not visible from $via"
    return 1
  fi
}

# Check again at the point of reset. A previously reset shard pod is
# already isolated and must not be assigned a new identity on each retry.
resettable_id() {
  local topology
  topology=$(read_view "$1") || return 1
  awk -v host="$1" -v mode="${2:-}" '
    mode=="shard" && ($8 || ($7 && $2!=host)) {bad=1}
    $7 && $6 && !$5 && !$8 {id=$1; role=$3}
    END {
      if (bad || !id) exit 1
      if (mode=="shard" && NR==1 && role=="master") print "isolated:" id
      else print id
    }' <<< "$topology"
}

# RESET HARD changes the local ID. On replay the surviving views can
# contain a different set of old IDs, including noaddr rows. Attribute
# each ID to an exact announced FQDN in at least one view or to a local
# pre-reset identity. Never infer ownership from failure flags alone.
shard_residue() {
  local leaving=$1 originals=$2 forgotten=$3 pod view
  shift 3
  # Run in command substitution. Do not accept a partial stream.
  set -o pipefail
  for pod in "$@"; do
    view=$(read_view "$pod" complete) || return 1
    printf '@ %s\n%s\n' "$pod" "$view"
  done | LC_ALL=C awk -v leaving="$leaving" -v originals="$originals" \
      -v survivors="$*" -v forgotten="$forgotten" '
    BEGIN {
      n=split(leaving, names, ",")
      for (i=1;i<=n;i++) departing[names[i]]=1
      n=split(survivors, names)
      for (i=1;i<=n;i++) live[names[i]]=1
      n=split(originals, pairs)
      for (i=1;i<=n;i++) {
        split(pairs[i], kv, "=")
        sub(/^isolated:/, "", kv[2])
        owner[kv[2]]=kv[1]
      }
      n=split(forgotten, names)
      for (i=1;i<=n;i++) gone[names[i]]=1
    }
    $1=="@" {via=$2; next}
    {
      if ($8 || ($1 in gone)) exit 1
      if ($7 && ($2!=via || !$6)) exit 1
      total[via]+=$5
      seen[$1]=1
      slots[$1]+=$5
      if ($2=="-") next
      if (!($2 in live) && !($2 in departing)) exit 1
      if (($1 in owner) && owner[$1]!=$2) exit 1
      owner[$1]=$2
    }
    END {
      for (host in live) if (total[host]!=16384) exit 1
      for (id in seen) {
        if (!(id in owner)) exit 1
        if (owner[id] in departing) {
          if (slots[id]) exit 1
          print id
        }
      }
    }'
}

# Sweep the union of matching ids from ALL survivors, then prove their
# absence, even on replay when the chosen vantage no longer sees the target.
# Only memberLeave may skip reset of an unreachable target, after fencing
# that path with a positive surviving-primary check.
purge_nodes() {
  local roster=$1 leaving=$2 mode=$3 shard list pod id topology out
  local removed="" leftover="" ids="" matches original remaining=() targets=() hosts=()
  IFS=, read -r -a targets <<< "$leaving"
  while read -r shard list; do
    IFS=, read -r -a hosts <<< "$list"
    for pod in "${hosts[@]}"; do
      [[ ",$leaving," == *",$pod,"* ]] && continue
      if [[ "$mode" == shard ]] && ! host_resolves "$pod"; then
        # The roster can still list a sibling already removed by a previous
        # shardRemove. Require proof from each survivor in both sweeps.
        leftover="${leftover:+$leftover,}$pod"
      else
        remaining+=("$pod")
      fi
    done
  done <<< "$roster"
  if [ "${#remaining[@]}" -eq 0 ]; then
    classify remove-roster yes 'no remaining nodes available'
    return 1
  fi

  if [[ "$mode" != unreachable ]]; then
    for pod in "${targets[@]}"; do
      id=$(resettable_id "$pod" "$mode") || {
        classify remove-reset yes "cannot prove that $pod is slotless"
        return 1
      }
      removed="$removed $pod=$id"
      if [[ "$id" != isolated:* ]]; then ids="$ids $id"; fi
    done
  fi

  if [[ "$mode" == shard ]]; then
    matches=$(shard_residue "$leaving" "$removed" "" "${remaining[@]}") || {
      classify remove-roster yes "cannot prove ownership, zero slots and closed migrations on all survivors"
      return 1
    }
    ids="$ids $matches"
  else
    for pod in "${remaining[@]}"; do
      topology=$(read_view "$pod") || { classify remove-roster yes "cannot read $pod"; return 1; }
      matches=$(awk -v leave=",$leaving," '
        index(leave, "," $2 ",") {if ($5 || $8) exit 1; print $1}
      ' <<< "$topology") || {
        classify remove-roster yes "departing slot owner visible on $pod"
        return 1
      }
      ids="$ids $matches"
    done
  fi
  ids=$(printf '%s\n' "$ids" | tr ' ' '\n' | LC_ALL=C sort -u)
  for original in $removed; do
    pod=${original%=*}
    if ! id=$(resettable_id "$pod" "$mode") || [[ "$id" != "${original#*=}" ]]; then
      classify remove-reset yes "identity or slot state changed on $pod"
      return 1
    fi
    if [[ "$id" != isolated:* ]] && ! command_ok "$pod" CLUSTER RESET HARD; then
      classify remove-reset yes "cannot safely reset $pod"
      return 1
    fi
  done

  for pod in "${remaining[@]}"; do
    for id in $ids; do
      out=$(command_on "$pod" CLUSTER FORGET "$id") || out=""
      case "$out" in
        OK|*"Unknown node"*) ;;
        *) classify remove-forget yes "failed to forget $id on $pod"; return 1 ;;
      esac
    done
  done

  if [[ "$mode" == shard ]]; then
    if ! matches=$(shard_residue "$leaving" "" "${ids//$'\n'/ }" "${remaining[@]}") ||
       [ -n "$matches" ]; then
      classify remove-confirm yes "cannot confirm absence of departing shard on all survivors"
      return 1
    fi
  else
    for pod in "${remaining[@]}"; do
      topology=$(read_view "$pod") || { classify remove-confirm yes "cannot verify $pod"; return 1; }
      if ! awk -v names=",$leaving," -v ids="${ids//$'\n'/ }" '
        BEGIN {n=split(ids, a); for (i=1;i<=n;i++) old[a[i]]=1}
        index(names, "," $2 ",") || ($1 in old) {exit 1}
      ' <<< "$topology"; then
        classify remove-confirm yes "departing node still present on $pod"
        return 1
      fi
    done
  fi
  for pod in ${leftover//,/ }; do
    if host_resolves "$pod"; then
      classify remove-confirm yes "$pod is resolvable again, retrying the sweep"
      return 1
    fi
  done
}
