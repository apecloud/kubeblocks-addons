#!/bin/bash
# Leave five seconds for kbagent and shell overhead.
BUDGET=${ORC_SWITCHOVER_BUDGET_SECONDS:-55}
deadline=$((SECONDS + BUDGET))
current=$KB_SWITCHOVER_CURRENT_NAME
candidate=$KB_SWITCHOVER_CANDIDATE_NAME

mysql_error() {
  echo "$*" >&2
  exit 1
}

remaining() {
  local stop=$deadline
  if (( stage_deadline < stop )); then
    stop=$stage_deadline
  fi
  echo $((stop - SECONDS))
}

orc() {
  local limit=$1 left
  shift
  left=$(remaining)
  if (( left < limit )); then
    limit=$left
  fi
  (( limit > 0 )) || return 75
  ORC_CLIENT_REQUEST_TIMEOUT=$limit /orc-scripts/orchestrator-client "$@"
}

valid_instances() {
  local line hostport='^[A-Za-z0-9._-]+:[0-9]+$'
  while IFS= read -r line; do
    [[ $line =~ $hostport ]] || return 1
  done <<< "$1"
}

precheck() {
  local command=$1 output attempt
  for ((attempt=1; attempt<=8; attempt++)); do
    if output=$(orc 3 -c "$command" -i "$current") &&
       valid_instances "$output" &&
       [[ $command != which-cluster-master || $output != *$'\n'* ]]; then
      echo "$output"
      return 0
    fi
    (( attempt < 8 && $(remaining) > 1 )) || break
    sleep 1
  done
  return 1
}

# Check the old and new primary in the same snapshot. Even an acknowledged
# takeover can leave the successor read-only or replicating from the old primary.
confirm_switched() {
  local attempt snapshot max_attempts=$((BUDGET / 2 + 1))
  stage_deadline=$deadline
  for ((attempt=1; attempt<=max_attempts; attempt++)); do
    # Reserve three seconds for this read and four for the alias write.
    (( $(remaining) >= 7 )) || break
    if snapshot=$(orc 3 -c api -path "cluster/instance/$current/3306") &&
       [[ -n $snapshot ]] &&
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
         $old.ReplicationIOThreadRuning == true and $old.ReplicationSQLThreadRuning == true and
         $new.ReadOnly == false and $new.IsCoMaster == false and
         ($upstream | type) == "string" and
         ($upstream == "" or $upstream == "_" or ($upstream | startswith("//")) or
          all(.[]; .Key.Hostname != $upstream)) and
         ($old | fresh) and ($new | fresh)
       ' <<< "$snapshot" >/dev/null; then
      return 0
    fi
    (( attempt < max_attempts && $(remaining) >= 9 )) || break
    sleep 2
  done
  mysql_error "ERROR[unconfirmed]: could not confirm switchover before the deadline, check the topology"
}

persist_cluster_alias() {
  # v3.2.6 leaves cluster_alias_override attached to the old primary.
  local attempt
  stage_deadline=$deadline
  for ((attempt=1; attempt<=6; attempt++)); do
    if orc 4 -c set-cluster-alias -i "$current" -alias "$CLUSTER_NAME"; then
      return 0
    fi
    (( attempt < 6 && $(remaining) > 2 )) || break
    sleep 2
  done
  mysql_error "ERROR[alias]: failed to persist the cluster alias"
}

if [[ $KB_SWITCHOVER_ROLE != primary ]]; then
  echo "Switchover not triggered for non-primary role, skipping."
  exit 0
fi

# Both read-only queries share the same eight seconds.
stage_deadline=$((SECONDS + 8))
master=$(precheck which-cluster-master) ||
  mysql_error "ERROR[precheck]: could not determine the current master"
if [[ $current != "${master%%:*}" ]]; then
  echo "Current instance is not the master, ensuring the cluster alias."
  persist_cluster_alias
  exit 0
fi

instances=$(precheck which-cluster-instances) ||
  mysql_error "ERROR[precheck]: could not determine the cluster instances"
if [[ $instances != *$'\n'* ]]; then
  echo "Only one instance in cluster, cannot switchover."
  exit 0
fi

takeover=(-c graceful-master-takeover-auto -i "$current")
if [[ -n $candidate ]]; then
  takeover+=(-d "$candidate")
fi

# Reserve a topology read, an alias write and two seconds of slack. Never
# resend the takeover if the client loses the response.
stage_deadline=$((deadline - 9))
start=$SECONDS
(( start < stage_deadline )) ||
  mysql_error "ERROR[unconfirmed]: insufficient time to initiate takeover"
echo "Takeover started at $(TZ=CST-8 date '+%Y-%m-%dT%H:%M:%S+08:00')" >&2
result=$(orc "$((deadline - start - 9))" "${takeover[@]}" 2>&1)
rc=$?
echo "Takeover ended at $(TZ=CST-8 date '+%Y-%m-%dT%H:%M:%S+08:00') elapsed=$((SECONDS - start))s rc=$rc" >&2
case $rc in
  0|75) confirm_switched ;;
  *) mysql_error "ERROR[orc-explicit]: takeover failed (rc=$rc) ${result%%$'\n'*}" ;;
esac

persist_cluster_alias
