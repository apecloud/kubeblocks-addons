#!/bin/bash
# Leave five seconds for kbagent and shell overhead.
BUDGET=${ORC_SWITCHOVER_BUDGET_SECONDS:-55}
start=$SECONDS
deadline=$((start + BUDGET))
current=$KB_SWITCHOVER_CURRENT_NAME
candidate=$KB_SWITCHOVER_CANDIDATE_NAME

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
  local snapshot
  snapshot=$(orc "$attempt_timeout" -c api -path "cluster/instance/$current/3306") || return 1
  [[ -n $snapshot ]] || return 1
  jq -e --arg current "$current" --arg candidate "$candidate" '
    def fresh: .IsLastCheckValid == true and .IsRecentlyChecked == true;
    def instance($host): map(select(.Key.Hostname == $host)) | first;
    instance($current) as $old |
    $old.MasterKey.Hostname as $host |
    instance($host) as $new |
    $new.MasterKey.Hostname as $upstream |
    type == "array" and
    ($host | type) == "string" and $host != "" and $host != $current and
    ($candidate == "" or $host == $candidate) and
    $old.ReadOnly == true and
    $old.ReplicationIOThreadRuning == true and $old.ReplicationSQLThreadRuning == true and
    $new.ReadOnly == false and $new.IsCoMaster == false and
    ($upstream | type) == "string" and
    ($upstream == "" or $upstream == "_" or ($upstream | startswith("//")) or
     all(.[]; .Key.Hostname != $upstream)) and
    ($old | fresh) and ($new | fresh)
  ' <<< "$snapshot" >/dev/null
}

# shellcheck disable=SC2329 # Invoked by retry_until.
persist_cluster_alias() {
  # v3.2.6 leaves cluster_alias_override attached to the old primary.
  orc "$attempt_timeout" -c set-cluster-alias -i "$current" -alias "$CLUSTER_NAME"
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
