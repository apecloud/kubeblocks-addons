#!/bin/bash

set -o pipefail

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

wait_to_retry() {
  local remaining=$(($1 - SECONDS))
  (( remaining > 0 )) || return 1
  if (( remaining > 3 )); then remaining=3; fi
  sleep "$remaining"
  (( SECONDS < $1 ))
}

# All hosts share one deadline. A zero timeout allows just the initial check.
wait_for_agents() {
  local timeout=$1 deadline=$((SECONDS + $1)) hosts host rc
  shift
  hosts=$(printf '%s\n' "$@")
  while true; do
    failed_hosts=()
    while IFS= read -r host; do
      if (( timeout > 0 && SECONDS >= deadline )); then
        failed_hosts+=("$host")
        continue
      fi
      rc=0
      agent_up "$host" || rc=$?
      if (( rc != 0 || (timeout > 0 && SECONDS > deadline) )); then
        failed_hosts+=("$host")
      fi
    done <<< "$hosts"
    (( ${#failed_hosts[@]} == 0 )) && return 0
    wait_to_retry "$deadline" || return 1
    hosts=$(printf '%s\n' "${failed_hosts[@]}")
  done
}

delete_signals() {
  local host deadline reply rc timeout=${NEBULA_BR_SIGNAL_TIMEOUT:-600}
  while IFS= read -r host; do
    deadline=$((SECONDS + timeout))
    while true; do
      rc=0
      reply=$(curl -fsS --max-time 10 "http://$host:8999/deleteSignal") || rc=$?
      if (( rc == 0 && (timeout == 0 || SECONDS <= deadline) )) && [ "$reply" = "signal file deleted successfully" ]; then
        break
      fi
      wait_to_retry "$deadline" || fail "Timed out deleting restore signal on $host"
    done
  done <<< "$1"
}

metad=$(metad_hosts)
[ -n "$metad" ] || fail "NEBULA_METAD_SVC is empty"
if [ "$IS_STORAGED" != true ]; then
  if wait_for_agents "${NEBULA_BR_GUARD_TIMEOUT:-120}" "$metad"; then
    echo "All metad restore agents are reachable. storaged will run BR restore."
    exit 0
  fi
  msg="NebulaGraph BR restore needs ALL components in restore mode, but metad ${failed_hosts[0]} is not. On KubeBlocks >=1.2 set restore parameter dataprotection.kubeblocks.io/source-target-name=<any>; on KubeBlocks 1.0/1.1 annotate graphd, metad and storaged in kubeblocks.io/restore-from-backup."
  printf '%s\n' "$msg"
  term_log="${DP_TERMINATION_LOG:-/dev/termination-log}"
  if [ -w "$term_log" ]; then
    printf '%s\n' "$msg" > "$term_log"
  fi
  exit 1
fi

graphd=$(csv_hosts "$GRAPHD_POD_FQDNS")
storaged=$(csv_hosts "$STORAGED_POD_FQDNS")
[ -n "$graphd" ] || fail "GRAPHD_POD_FQDNS is empty"
[ -n "$storaged" ] || fail "STORAGED_POD_FQDNS is empty"
wait_for_agents "${NEBULA_BR_PREFLIGHT_TIMEOUT:-600}" "$metad" "$graphd" "$storaged" ||
  fail "Unreachable restore agents on port 8999: ${failed_hosts[*]}"

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH=$DP_BACKUP_BASE_PATH
backup_name=$(datasafed list -d / | sort -Vr | sed -n '1p') || fail "Cannot list backups"
[ -n "${backup_name//[[:space:]]/}" ] || fail "No backup directory found"
backup_name=$(basename "$backup_name") || fail "Cannot determine backup name"
[ -n "$backup_name" ] || fail "Empty backup name"

load_s3_config || fail "Cannot read S3 configuration"
br_log=$(mktemp) || fail "Cannot create BR log"
trap 'rm -f "$br_log"' EXIT
retries=0
while true; do
  rc=0
  br restore full --meta "${NEBULA_METAD_SVC%%,*}" --storage "$(storage_uri)" \
    --name "$backup_name" "${S3_ARGS[@]}" 2>&1 | redact_br_output | tee "$br_log" || rc=$?
  (( rc == 0 )) && break
  # ADD HOSTS runs asynchronously. BR checks topology before it stops services.
  if (( retries >= ${NEBULA_BR_TOPOLOGY_RETRIES:-10} )) || ! grep -Fq 'physical topology' "$br_log"; then
    exit 1
  fi
  retries=$((retries + 1))
  sleep 15
done

sleep 10
delete_signals "$metad"
sleep 5
delete_signals "$graphd"
delete_signals "$storaged"
