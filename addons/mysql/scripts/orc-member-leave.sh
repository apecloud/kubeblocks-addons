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

# memberLeave contract: KubeBlocks injects the LEAVING member's identity as
# KB_LEAVE_MEMBER_POD_NAME; the action may execute on a different pod, so
# KB_AGENT_POD_NAME (the execution pod) is only a fallback for older runtimes.
leave_member="${KB_LEAVE_MEMBER_POD_NAME-${KB_AGENT_POD_NAME:-}}"
if [[ -z "${leave_member//[[:space:]]/}" ]]; then
  mysql_error "Missing leaving member pod name"
fi

# Forget instance from Orchestrator
if /kubeblocks/orchestrator-client -c forget -i "${leave_member}" 2>&1; then
  mysql_note "Forget command executed"
else
  mysql_note "Forget command failed, continuing anyway"
fi

sleep 3

# Search returns an array even when the member is absent. An instance lookup
# returns an error both for an unknown instance and for a failed query.
mysql_note "Verifying instance was forgotten..."
query=$(jq -rn --arg name "$leave_member" '$name | @uri') ||
  mysql_error "Could not encode member name for verification"
response=$(/kubeblocks/orchestrator-client -c api -path "search?s=$query") ||
  mysql_error "Could not verify removal of ${leave_member} (rc=$?)"
present=$(jq -sr --arg name "$leave_member" '
  if length == 1 and (.[0] | type == "array" and all(.[];
      type == "object" and (.Key | type == "object") and
      (.Key.Hostname | type == "string" and length > 0)))
  then any(.[0][].Key.Hostname; . == $name or split(".")[0] == $name)
  else error("invalid member search response") end
' <<< "$response") || mysql_error "Invalid Orchestrator search response for ${leave_member}"
if [[ "$present" == true ]]; then
  mysql_error "Instance ${leave_member} still exists in Orchestrator"
fi
mysql_note "Instance ${leave_member} successfully removed from Orchestrator"
