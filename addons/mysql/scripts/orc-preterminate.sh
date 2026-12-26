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

cleanup_unconfirmed() {
  mysql_warn "Warning: Orchestrator cleanup for ${CLUSTER_NAME} could not be confirmed; continuing deletion"
  exit 0
}

run_orchestrator_client() {
  local remaining=$((deadline - SECONDS)) rc last_error
  (( remaining > 0 )) || cleanup_unconfirmed
  if response=$(/scripts/orchestrator-client "$@" 2>"$client_err"); then
    return 0
  else
    rc=$?
  fi

  # The client uses exit 1 for both transport and server errors.
  # Raw API commands preserve a business error object on stdout.
  if jq -e 'objects | .Code == "ERROR"' <<< "$response" >/dev/null 2>&1; then
    mysql_error "Orchestrator rejected $* for ${CLUSTER_NAME}"
  fi
  # Earlier curl retries can precede a final business rejection.
  last_error=$(tail -n 1 "$client_err")
  if [[ $rc == 124 || $rc == 137 ]] || { [[ -z "$last_error" ]] && (( SECONDS >= deadline )); } ||
      grep -Eq '^([^[:space:]]+\[[0-9]+\]: )?Cannot access orchestrator([ .(]|$)|^curl: \((5|6|7|18|28|35|52|55|56)\)' <<< "$last_error"; then
    cleanup_unconfirmed
  fi
  mysql_error "Orchestrator command failed for ${CLUSTER_NAME}: $* (rc=$rc)"
}

read_cluster_presence() {
  run_orchestrator_client -c api -path clusters-info
  present=$(jq -sr --arg name "$CLUSTER_NAME" --arg target "${instance_cluster:-$CLUSTER_NAME}" '
    if length == 1 and (.[0] | type == "array" and all(.[];
        type == "object" and (.ClusterName | type == "string" and length > 0) and
        (.ClusterAlias | type == "string")))
    then any(.[0][]; .ClusterName == $name or .ClusterAlias == $name or .ClusterName == $target or .ClusterAlias == $target)
    else error("invalid cluster list") end
  ' <<< "$response") || mysql_error "Invalid Orchestrator cluster list"
  # which-cluster can resolve a missing Pod to a similarly named cluster.
  if [[ "$present" == false && -n "${KB_AGENT_POD_NAME:-}" ]]; then
    local query match
    query=$(jq -rn --arg pod "$KB_AGENT_POD_NAME" '$pod | @uri') ||
      mysql_error "Could not encode Orchestrator Pod name"
    run_orchestrator_client -c api -path "search?s=$query"
    match=$(jq -sr --arg pod "$KB_AGENT_POD_NAME" --arg component "${CLUSTER_COMPONENT_NAME:-}" \
        --arg ns "${CLUSTER_NAMESPACE:-}" '
      # MySQL reports pod.component-headless. Check the namespace when qualified.
      def local_host:
        ($pod + "." + $component + "-headless") as $host |
        ($host + "." + $ns) as $qualified |
        . == $pod or
        ($component != "" and . == $host) or
        ($component != "" and $ns != "" and
          (. == $qualified or . == ($qualified + ".svc") or startswith($qualified + ".svc.")));
      if length == 1 and (.[0] | type == "array" and all(.[];
          (.Key.Hostname | type == "string" and length > 0) and (.Key.Port | type == "number")))
      then .[0] | map(select((.Key.Hostname | local_host) and .Key.Port == 3306) | .ClusterName) | unique
      else error("invalid search response") end |
      if length == 0 then ""
      elif length == 1 and (.[0] | type == "string" and length > 0 and (test("[[:space:]]") | not))
      then .[0]
      else error("invalid cluster identity") end
    ' <<< "$response") || mysql_error "Invalid Orchestrator instance search"
    if [[ -n "$match" ]]; then
      present=true
      if [[ "$1" == lookup ]]; then instance_cluster=$match; fi
    fi
  fi
}

forget_cluster() {
  local remaining response present instance_cluster=''
  read_cluster_presence lookup
  if [[ "$present" == false ]]; then
    mysql_note "Cluster ${CLUSTER_NAME} already absent from Orchestrator"
    return 0
  fi
  if [[ -n "$instance_cluster" ]]; then
    run_orchestrator_client -c forget-cluster -i "$instance_cluster"
  else
    run_orchestrator_client -c forget-cluster -alias "$CLUSTER_NAME"
  fi

  remaining=$((deadline - SECONDS))
  (( remaining > 0 )) || cleanup_unconfirmed
  sleep "$((remaining < 3 ? remaining : 3))"
  read_cluster_presence verify
  if [[ "$present" == true ]]; then
    mysql_error "Cluster ${CLUSTER_NAME} still exists in Orchestrator"
  fi
  mysql_note "Cluster ${CLUSTER_NAME} successfully removed from Orchestrator"
}

[[ -n "${CLUSTER_NAME//[[:space:]]/}" ]] || mysql_error "CLUSTER_NAME is required"
budget="${ORC_PRETERMINATE_CLIENT_TIMEOUT_SECONDS:-8}"
[[ "$budget" =~ ^(0|[1-9][0-9]*)$ ]] || mysql_error "Invalid preTerminate timeout"
[[ "$budget" != 0 ]] || cleanup_unconfirmed
# Leave time to reap the worker before the default 30-second action timeout.
if (( ${#budget} > 2 )) || (( budget > 29 )); then budget=29; fi
deadline=$((SECONDS + budget))
client_err=$(mktemp) || mysql_error "Cannot capture Orchestrator diagnostics"
trap 'rm -f "$client_err"' EXIT

# One process group owns all cleanup commands and their output pipes.
set -m
( set +m; forget_cluster ) &
worker=$!
(
  set +m
  command -p sleep "$budget"
  kill -KILL -- "-$worker"
) >/dev/null 2>&1 &
timer=$!
set +m
rc=0
wait "$worker" 2>/dev/null || rc=$?
kill -KILL -- "-$timer" 2>/dev/null || :
wait "$timer" 2>/dev/null || :
if [[ $rc == 137 || $rc == 124 ]]; then
  kill -KILL -- "-$worker" 2>/dev/null || :
  cleanup_unconfirmed
fi
exit "$rc"
