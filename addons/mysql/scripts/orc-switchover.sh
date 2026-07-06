#!/bin/bash
# Logging functions
mysql_log() {
  local text="$*"; if [ "$#" -eq 0 ]; then text="$(cat)"; fi
  printf '%s\n'  "$text"
}
mysql_note() {
  mysql_log "$@"
}
mysql_warn() {
  mysql_log "$@" >&2
}
mysql_error() {
  mysql_log "$@" >&2
  exit 1
}

persist_cluster_alias() {
  # Graceful takeover moves cluster_alias but v3.2.6 leaves cluster_alias_override
  # attached to the old primary. Persist it for the new topology before returning.
  for attempt in 1 2 3 4 5 6; do
    # Use the chart client: the tools image may still bundle an older client.
    if /scripts/orchestrator-client -c set-cluster-alias \
        -i "${KB_SWITCHOVER_CURRENT_NAME}" -alias "${CLUSTER_NAME}"; then
      return 0
    fi
    sleep 5
  done
  mysql_error "Switchover completed, but failed to persist the cluster alias"
}

# Check pod role
if [[ "$KB_SWITCHOVER_ROLE" != "primary" ]]; then
  mysql_note "Switchover not triggered for non-primary role, skipping."
  exit 0
fi

# Skip if KB_SWITCHOVER_CURRENT_NAME is not the master
master_from_orc=$(/kubeblocks/orchestrator-client -c which-cluster-master -i "${KB_SWITCHOVER_CURRENT_NAME}") ||
  mysql_error "Could not query current master from Orchestrator (rc=$?)"
master_host=${master_from_orc%%:*}
if [[ -z "$master_host" || "$master_host" == null || "$master_from_orc" == *[[:space:]]* ]]; then
  mysql_error "Could not determine current master from Orchestrator"
fi

if [ "${KB_SWITCHOVER_CURRENT_NAME}" != "$master_host" ]; then
  mysql_note "Current instance is not the master, ensuring the cluster alias."
  persist_cluster_alias
  exit 0
fi

# Skip switch if there is only one instance
instances=$(/kubeblocks/orchestrator-client -c which-cluster-instances -i "${KB_SWITCHOVER_CURRENT_NAME}") ||
  mysql_error "Could not list cluster instances from Orchestrator (rc=$?)"
instance_count=$(awk '
  /^[[:space:]]*$/ { next }
  !/^[^:[:space:]]+:[0-9]+$/ || /^null:/ { exit 1 }
  { count++ }
  END { print count + 0 }
' <<< "$instances") || mysql_error "Could not validate and count cluster instances (rc=$?)"
if ! [[ "$instance_count" =~ ^[0-9]+$ ]]; then
  mysql_error "Invalid cluster instance count"
fi
if [ "$instance_count" -eq 0 ]; then
  mysql_error "Orchestrator returned no cluster instances"
fi
if [ "$instance_count" -eq 1 ]; then
  mysql_note "Only one instance in cluster, cannot switchover."
  exit 0
fi

if [ -n "$KB_SWITCHOVER_CANDIDATE_NAME" ]; then
  # Switchover to specific candidate
  mysql_note "Initiating graceful switchover to: ${KB_SWITCHOVER_CANDIDATE_NAME}"
  result=$(/kubeblocks/orchestrator-client -c graceful-master-takeover-auto \
    -i "${KB_SWITCHOVER_CURRENT_NAME}" \
    -d "${KB_SWITCHOVER_CANDIDATE_NAME}")
  exit_code=$?
else
  # Auto-select candidate
  mysql_note "Initiating graceful switchover with auto-selected candidate"
  result=$(/kubeblocks/orchestrator-client -c graceful-master-takeover-auto \
    -i "${KB_SWITCHOVER_CURRENT_NAME}")
  exit_code=$?
fi

if [ $exit_code -ne 0 ]; then
  mysql_error "Switchover command failed with exit code ${exit_code}: ${result}"
fi

persist_cluster_alias
