#!/bin/bash
set -exo pipefail

# shellcheck disable=SC1091
. "/scripts/common.sh"

list_members() {
  local endpoint="$1"
  local phase="$2"

  log "Member list $phase member add:"
  if ! exec_etcdctl "$endpoint" member list -w table; then
    log "WARNING: Failed to list members $phase member add"
  fi
}

add_member() {
  local leader_endpoint join_member_endpoint peer_protocol
  local leader_client_endpoint add_status

  leader_pod_name="${LEADER_POD_FQDN%%.*}"
  leader_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$leader_pod_name" "$LEADER_POD_FQDN")
  join_member_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$KB_JOIN_MEMBER_POD_NAME" "$KB_JOIN_MEMBER_POD_FQDN")
  peer_protocol=$(get_protocol "initial-advertise-peer-urls")
  leader_client_endpoint="$leader_endpoint:2379"
  add_status=0

  log "Adding member $KB_JOIN_MEMBER_POD_NAME to cluster via leader $leader_endpoint"
  log "Join member peer URL: $peer_protocol://$join_member_endpoint:2380"
  list_members "$leader_client_endpoint" "before"
  exec_etcdctl "$leader_client_endpoint" member add "$KB_JOIN_MEMBER_POD_NAME" --peer-urls="$peer_protocol://$join_member_endpoint:2380" || add_status=$?
  list_members "$leader_client_endpoint" "after"
  [ "$add_status" -ne 0 ] && error_exit "Failed to join member"
  log "Member $KB_JOIN_MEMBER_POD_NAME joined cluster via leader $leader_endpoint"
}

# Shellspec magic
setup_shellspec

# main
load_common_library
add_member
