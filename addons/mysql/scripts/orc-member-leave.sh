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

query=$(jq -rn --arg name "$leave_member" '$name | @uri') ||
  mysql_error "Could not encode member name for verification"

# Only a valid search with no exact pod match proves absence.
search_member() {
  local response
  response=$(/orc-scripts/orchestrator-client -c api -path "search?s=$query") ||
    mysql_error "Could not search for ${leave_member} (rc=$?)"
  jq -sr --arg name "$leave_member" --arg component "${CLUSTER_COMPONENT_NAME:-}" \
      --arg ns "${CLUSTER_NAMESPACE:-}" '
    # A shared Orchestrator can return the same pod name in multiple namespaces.
    def local_member:
      ($name + "." + $component + "-headless") as $host |
      ($host + "." + $ns) as $qualified |
      . == $name or
      ($component != "" and . == $host) or
      ($component != "" and $ns != "" and
        (. == $qualified or . == ($qualified + ".svc") or startswith($qualified + ".svc.")));
    if length == 1 and (.[0] | type == "array" and all(.[];
        type == "object" and (.Key | type == "object") and
        (.Key.Hostname | type == "string" and length > 0 and (test("[[:space:]]") | not))))
    then .[0] | map(.Key | select(.Hostname | local_member))
    else error("invalid member search response") end |
    if length == 0 then empty
    elif length == 1 and (.[0].Port | type == "number" and . == floor and . >= 1 and . <= 65535)
    then .[0] | "\(.Hostname):\(.Port | floor)"
    else error("ambiguous member or invalid port") end
  ' <<< "$response" || mysql_error "Invalid Orchestrator search response for ${leave_member}"
}

# Orchestrator can resolve a missing mysql-1 to mysql-10 on a retry.
instance=$(search_member) || exit 1
if [[ -n "$instance" ]]; then
  /orc-scripts/orchestrator-client -c forget -i "$instance" 2>&1 ||
    mysql_note "Forget command failed, verifying removal"
  sleep 3
  instance=$(search_member) || exit 1
  if [[ -n "$instance" ]]; then
    mysql_error "Instance ${leave_member} still exists in Orchestrator"
  fi
fi
mysql_note "Instance ${leave_member} successfully removed from Orchestrator"
