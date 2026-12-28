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
  # A replay can resolve the same hint to a different cluster after deletion.
  if [[ $2 == forget-cluster ]]; then
    local -x ORC_CLIENT_REQUEST_TIMEOUT=$remaining
  fi
  if response=$(/scripts/orchestrator-client "$@" 2>"$client_err"); then
    return 0
  else
    rc=$?
  fi

  # The client uses exit 1 for both transport and server errors.
  # Raw API commands preserve a business error object on stdout.
  if [[ -n "$response" ]] && jq -e 'objects | .Code == "ERROR"' <<< "$response" >/dev/null 2>&1; then
    mysql_error "Orchestrator rejected $* for ${CLUSTER_NAME}"
  fi
  # A lost write response leaves the outcome to the normal readback.
  if [[ $2 == forget-cluster && $rc == 75 ]]; then
    forget_uncertain=true
    return 0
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
  local local_cluster_jq='
    def valid_cluster: type == "string" and length > 0 and (test("[[:space:]]") | not);
    # A replica with a short hostname can inherit the ClusterName of a remote primary.
    def local_cluster:
      sub(":[0-9]+$"; "") | split(".") |
      if length >= 2 and (.[1] | endswith("-headless")) then
        ($component == "" or .[1] == ($component + "-headless")) and
        ($ns == "" or length < 3 or (.[2] == $ns and (length < 4 or .[3] == "svc")))
      else true end;
  '
  local match
  match=$(jq -sr --arg target "${instance_cluster:-$CLUSTER_NAME}" --arg resolved "$resolved_cluster" \
      --arg component "${CLUSTER_COMPONENT_NAME:-}" --arg ns "${CLUSTER_NAMESPACE:-}" "$local_cluster_jq"'
    if length == 1 and (.[0] | type == "array" and all(.[];
        type == "object" and (.ClusterName | valid_cluster) and (.ClusterAlias | type == "string")))
    then .[0]
    else error("invalid cluster list") end |
    # Forget can reset the alias while leaving the original cluster in the list.
    if $resolved != "" and any(.[]; .ClusterName == $resolved) then [$resolved]
    else map(select(.ClusterName == $target or .ClusterAlias == $target) | .ClusterName) | unique end |
    . as $matches | map(select(local_cluster)) |
    if length == 0 then "absent"
    elif ($matches | length) == 1 then "present:" + .[0]
    else "ambiguous" end
  ' <<< "$response") || {
    [[ $1 == lookup || $forget_uncertain == true ]] && cleanup_unconfirmed
    mysql_error "Invalid Orchestrator cluster list"
  }
  # A shared alias cannot safely identify a target, even with one local match.
  [[ "$match" != ambiguous ]] || cleanup_unconfirmed
  if [[ "$match" == present:* ]]; then
    present=true
    if [[ $1 == lookup ]]; then resolved_cluster=${match#present:}; fi
    return 0
  fi
  present=false
  # which-cluster can resolve a missing Pod to a similarly named cluster.
  if [[ -n "${KB_AGENT_POD_NAME:-}" ]]; then
    local query
    query=$(jq -rn --arg pod "$KB_AGENT_POD_NAME" '$pod | @uri') ||
      mysql_error "Could not encode Orchestrator Pod name"
    run_orchestrator_client -c api -path "search?s=$query"
    match=$(jq -sr --arg pod "$KB_AGENT_POD_NAME" --arg component "${CLUSTER_COMPONENT_NAME:-}" \
        --arg ns "${CLUSTER_NAMESPACE:-}" "$local_cluster_jq"'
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
      then .[0] | map(select((.Key.Hostname | local_host) and .Key.Port == 3306) | .ClusterName)
      else error("invalid search response") end |
      if all(.[]; valid_cluster)
      then map(select(local_cluster)) | unique
      else error("invalid cluster identity") end |
      if length == 0 then ""
      elif length == 1 then .[0]
      else error("invalid cluster identity") end
    ' <<< "$response") || {
      [[ $1 == lookup || $forget_uncertain == true ]] && cleanup_unconfirmed
      mysql_error "Invalid Orchestrator instance search response"
    }
    if [[ -n "$match" ]]; then
      present=true
      if [[ "$1" == lookup ]]; then instance_cluster=$match; fi
    fi
  fi
}

forget_cluster() {
  local remaining response present instance_cluster='' resolved_cluster='' forget_uncertain=false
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
