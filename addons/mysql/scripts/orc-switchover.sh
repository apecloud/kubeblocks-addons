#!/bin/bash
# Leave five seconds for kbagent and shell overhead.
BUDGET=${ORC_SWITCHOVER_BUDGET_SECONDS:-55}
start=$SECONDS
deadline=$((start + BUDGET))
current=$KB_SWITCHOVER_CURRENT_NAME
candidate=$KB_SWITCHOVER_CANDIDATE_NAME
verified_cluster=

mysql_error() {
  echo "$*" >&2
  exit 1
}

orc() {
  local limit=$1 left=$((deadline - SECONDS))
  shift
  if (( left < limit )); then
    limit=$left
  fi
  (( limit > 0 )) || return 75
  ORC_CLIENT_REQUEST_TIMEOUT=$limit /orc-scripts/orchestrator-client "$@"
}

# Run the callback in this shell so it can read attempt_timeout and save results.
retry_until() {
  local cutoff=$1 interval=$2 cap=$3 attempt_timeout
  shift 3
  while :; do
    attempt_timeout=$((cutoff - SECONDS))
    if (( attempt_timeout > cap )); then
      attempt_timeout=$cap
    fi
    (( attempt_timeout > 0 )) || return 1
    "$@" && return 0
    (( cutoff - SECONDS > interval )) || return 1
    sleep "$interval"
  done
}

# shellcheck disable=SC2329 # Invoked by retry_until.
precheck() {
  local hostport='^[A-Za-z0-9._-]+:[0-9]+$'
  # Preserve extra blank lines that command substitution would otherwise strip.
  master=$(orc "$attempt_timeout" -c which-cluster-master -i "$current" && printf .) || return 1
  master=${master%.}
  master=${master%$'\n'}
  [[ $master =~ $hostport ]]
}

# Check the old and new primary in the same snapshot. Even an acknowledged
# takeover can leave the successor read-only or replicating from the old primary.
# shellcheck disable=SC2329 # Invoked by retry_until.
confirm_switched() {
  local limit=${1:-$attempt_timeout} snapshot cluster
  snapshot=$(orc "$limit" -c api -path "cluster/instance/$current/3306") || return 1
  [[ -n $snapshot ]] || return 1
  cluster=$(jq -er --arg current "$current" --arg candidate "$candidate" \
    --arg known_pods "${MYSQL_POD_FQDN_LIST:-}" '
    def fresh: .IsLastCheckValid == true and .IsRecentlyChecked == true;
    def instance($host): map(select(.Key.Hostname == $host)) | first;
    def same_host($a; $b):
      ($a | type) == "string" and ($b | type) == "string" and
      (($a | sub("\\.+$"; "")) as $x |
       ($b | sub("\\.+$"; "")) as $y |
       $x != "" and $y != "" and
       ($x == $y or ($x | startswith($y + ".")) or ($y | startswith($x + "."))));
    select(type == "array") |
    ($known_pods | split(",") |
     map(sub("^[ \t\r\n]+"; "") | sub("[ \t\r\n]+$"; "")) | map(select(. != ""))) as $pods |
    instance($current) as $old |
    $old.MasterKey.Hostname as $host |
    instance($host) as $new |
    $new.MasterKey.Hostname as $upstream |
    (if $new.Key.Port == null then 3306 else $new.Key.Port end) as $port |
    select(($port | type) == "number" and ($port | floor) == $port and $port > 0) |
    "\($host):\($port)" as $cluster |
    select(
      ($host | type) == "string" and $host != "" and $host != $current and
      ($candidate == "" or $host == $candidate) and
      ($old.ClusterName == null or $old.ClusterName == "" or $old.ClusterName == $cluster) and
      ($new.ClusterName == null or $new.ClusterName == "" or $new.ClusterName == $cluster) and
      $old.ReadOnly == true and
      $old.ReplicationIOThreadRuning == true and $old.ReplicationSQLThreadRuning == true and
      $new.ReadOnly == false and $new.IsCoMaster == false and
      ($upstream | type) == "string" and
      ($upstream == "" or $upstream == "_" or ($upstream | startswith("//")) or
       (all(.[]; same_host(.Key.Hostname; $upstream) | not) and
        all($pods[]; same_host(.; $upstream) | not))) and
      ($old | fresh) and ($new | fresh)
    ) | $cluster
  ' <<< "$snapshot") || return 1
  verified_cluster=$cluster
}

# shellcheck disable=SC2329 # Invoked by retry_until.
persist_cluster_alias() {
  local rc=0
  if [[ -z $verified_cluster ]]; then
    confirm_switched 3 || return 1
  fi
  ORC_CLIENT_EXPECTED_CLUSTER=$verified_cluster \
    orc "$attempt_timeout" -c set-cluster-alias -i "$current" -alias "$CLUSTER_NAME" && return 0
  rc=$?
  # If cluster-info disagrees with the snapshot, verify again on the next attempt.
  if (( rc == 76 )); then
    verified_cluster=
  fi
  return 1
}

if [[ $KB_SWITCHOVER_ROLE != primary ]]; then
  echo "Switchover not triggered for non-primary role, skipping."
  exit 0
fi

precheck_deadline=$((start + 8 < deadline ? start + 8 : deadline))
retry_until "$precheck_deadline" 1 3 precheck ||
  mysql_error "ERROR[precheck]: could not determine the current master"

if [[ ${master%%:*} == "$current" ]]; then
  takeover=(-c graceful-master-takeover-auto -i "$current")
  if [[ -n $candidate ]]; then
    takeover+=(-d "$candidate")
  fi

  # Send takeover once. Reserve time to verify topology and persist the alias.
  takeover_start=$SECONDS
  takeover_timeout=$((deadline - 9 - takeover_start))
  (( takeover_timeout > 0 )) ||
    mysql_error "ERROR[unconfirmed]: insufficient time to initiate takeover"
  echo "Takeover started at $(TZ=CST-8 date '+%Y-%m-%dT%H:%M:%S+08:00')" >&2
  result=$(orc "$takeover_timeout" "${takeover[@]}" 2>&1)
  rc=$?
  echo "Takeover ended at $(TZ=CST-8 date '+%Y-%m-%dT%H:%M:%S+08:00') elapsed=$((SECONDS - takeover_start))s rc=$rc" >&2
  if (( rc == 1 )); then
    mysql_error "ERROR[orc-explicit]: takeover failed (rc=$rc) ${result%%$'\n'*}"
  fi
fi

# A retry may find a different primary than the requested candidate.
retry_until "$((deadline - 4))" 2 3 confirm_switched ||
  mysql_error "ERROR[unconfirmed]: could not confirm switchover before the deadline, check the topology"
retry_until "$deadline" 2 4 persist_cluster_alias ||
  mysql_error "ERROR[alias]: failed to persist the cluster alias"
exit 0
