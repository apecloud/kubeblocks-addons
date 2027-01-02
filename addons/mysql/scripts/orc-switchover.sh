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

# A detached old primary can still report itself as the cluster master.
find_new_master() {
  local -a peers=("$candidate")
  local peer reply host left limit
  if [[ -z $candidate ]]; then
    IFS=, read -r -a peers <<< "${MYSQL_POD_FQDN_LIST:-}"
  fi
  for peer in "${peers[@]}"; do
    # Orchestrator keys instances by @@hostname, the short Pod name.
    if [[ -z $candidate ]]; then
      peer=${peer#"${peer%%[![:space:]]*}"}
      peer=${peer%"${peer##*[![:space:]]}"}
      peer=${peer%%.*}
    fi
    [[ -n $peer && $peer != "$current" ]] || continue
    left=$((deadline - SECONDS))
    (( left > 0 )) || return 1
    limit=$((left < 3 ? left : 3))
    reply=$(orc "$limit" -c which-cluster-master -i "$peer" && printf .) || continue
    reply=${reply%.}
    reply=${reply%$'\n'}
    [[ $reply =~ ^[A-Za-z0-9._-]+:[1-9][0-9]*$ ]] || continue
    host=${reply%%:*}
    [[ $host != "$current" && $host != null ]] || continue
    [[ -z $candidate || $host == "$candidate" ]] || return 1
    printf '%s\n' "$reply"
    return 0
  done
  return 1
}

reattach_demoted_self() {
  { set +x; } 2>/dev/null
  local primary new_host new_port left conn_timeout state read_only version options
  primary=$(find_new_master) || return 1
  new_host=${primary%%:*}
  new_port=${primary##*:}
  [[ -n ${MYSQL_ROOT_USER:-} ]] || return 1
  local -a client=(mysql --host=127.0.0.1 --port=3306 --user="$MYSQL_ROOT_USER")

  left=$((deadline - SECONDS))
  (( left > 0 )) || return 1
  conn_timeout=$((left < 5 ? left : 5))
  state=$(MYSQL_PWD="${MYSQL_ROOT_PASSWORD-}" "${client[@]}" --connect-timeout="$conn_timeout" \
    -Nse 'SELECT @@global.read_only, @@global.version;' 2>/dev/null) || return 1
  read -r read_only version <<< "$state" || return 1
  [[ ( $read_only == 1 || $read_only == ON ) && -n $version ]] || return 1

  if [[ $version == 5.7* ]]; then
    options='MASTER_AUTO_POSITION=1'
  else
    options='SOURCE_AUTO_POSITION=1, SOURCE_SSL=1'
  fi
  # One batch without --force stops at a failed CHANGE instead of starting a broken channel.
  left=$((deadline - SECONDS))
  (( left > 0 )) || return 1
  conn_timeout=$((left < 5 ? left : 5))
  MYSQL_PWD="${MYSQL_ROOT_PASSWORD-}" "${client[@]}" --connect-timeout="$conn_timeout" >/dev/null 2>&1 <<SQL || return 1
STOP SLAVE;
CHANGE MASTER TO $options,
  MASTER_CONNECT_RETRY=1, MASTER_RETRY_COUNT=86400,
  MASTER_HOST='$new_host', MASTER_PORT=$new_port,
  MASTER_USER='$MYSQL_ROOT_USER', MASTER_PASSWORD='${MYSQL_ROOT_PASSWORD-}';
START SLAVE;
SQL
  left=$((deadline - SECONDS))
  if (( left > 0 )); then
    orc "$((left < 3 ? left : 3))" -c discover -i "$current" >/dev/null 2>&1 || true
  fi
  return 0
}

# Check the old and new primary in the same snapshot. Even an acknowledged
# takeover can leave the successor read-only or replicating from the old primary.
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
  # A timeout may leave takeover running on the server. Only repair an explicit failure.
  if (( rc == 1 )) && ! reattach_demoted_self; then
    mysql_error "ERROR[orc-explicit]: takeover failed (rc=$rc) ${result%%$'\n'*}"
  fi
else
  left=$((deadline - SECONDS))
  if (( left > 0 )) && ! confirm_switched "$((left < 3 ? left : 3))"; then
    reattach_demoted_self || true
  fi
fi

# A retry may find a different primary than the requested candidate.
if [[ -z $verified_cluster ]]; then
  retry_until "$((deadline - 4))" 2 3 confirm_switched ||
    mysql_error "ERROR[unconfirmed]: could not confirm switchover before the deadline, check the topology"
fi
retry_until "$deadline" 2 4 persist_cluster_alias ||
  mysql_error "ERROR[alias]: failed to persist the cluster alias"
exit 0
