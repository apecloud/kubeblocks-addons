#!/bin/bash
set -exo pipefail

# shellcheck disable=SC1091
. "/scripts/common.sh"

# Return 0 for the intended voter, 1 if absent, and 2 for an identity conflict
# or unreadable membership. Newly added members may not have a name yet.
check_join_member() {
  # The action captures stderr too. Keep raw membership out of xtrace and
  # save nonzero results before errexit can interrupt trace restoration.
  local flags=$- result=0
  set +x
  check_join_member_untraced "$@" || result=$?
  if [[ $flags == *x* ]]; then
    set -x
  fi
  return "$result"
}

check_join_member_untraced() {
  local endpoint="$1" peer_url="$2" members
  if ! members=$(exec_etcdctl "$endpoint" member list -w simple); then
    join_membership_query_error=" (query failed)"
    log "Failed to query membership via $endpoint"
    return 2
  fi
  join_membership_query_error=""
  join_membership_snapshot="${members:-<(empty)>}"
  printf '%s\n' "$members" | awk -F ', ' -v name="$KB_JOIN_MEMBER_POD_NAME" -v peer="$peer_url" '
    NF != 6 || $1 !~ /^[0-9a-f]+$/ || ($2 != "started" && $2 != "unstarted") { invalid=1; next }
    $2 == "started" && $3 == "" { invalid=1; next }
    $4 == "" || ($6 != "true" && $6 != "false") { invalid=1; next }
    $4 == peer {
      found++
      if (($3 != "" && $3 != name) || $6 != "false") conflict=1
    }
    $3 == name && $4 != peer { conflict=1 }
    END {
      if (invalid || conflict || found > 1) exit 2
      if (found == 1) exit 0
      exit 1
    }'
}

# Limit the membership snapshot written to /tmp/member-join.log.
log_join_membership() (
  set +x
  log "Last observed membership${join_membership_query_error}: $(printf '%s\n' "$join_membership_snapshot" | awk 'NR <= 20 { print substr($0, 1, 512) }')"
)

# Reconcile engine registration, including add committed but reply/state lost.
add_member() {
  local leader_endpoint join_member_endpoint peer_protocol peer_url status
  local join_membership_snapshot="<not observed>" join_membership_query_error=""

  leader_pod_name="${LEADER_POD_FQDN%%.*}"
  leader_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$leader_pod_name" "$LEADER_POD_FQDN")
  join_member_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$KB_JOIN_MEMBER_POD_NAME" "$KB_JOIN_MEMBER_POD_FQDN")
  if [ -z "$KB_JOIN_MEMBER_POD_NAME" ] || [ -z "$leader_endpoint" ] || [ -z "$join_member_endpoint" ]; then
    error_exit "Missing member name or endpoint"
    return 1
  fi
  peer_protocol=$(get_protocol "initial-advertise-peer-urls")
  peer_url="$peer_protocol://$join_member_endpoint:2380"

  log "memberJoin runner=${HOSTNAME:-unknown} target=$KB_JOIN_MEMBER_POD_NAME peer=$peer_url leader=$leader_endpoint"
  if check_join_member "$leader_endpoint:2379" "$peer_url"; then
    log "Member $KB_JOIN_MEMBER_POD_NAME already registered; skipping add"
    return 0
  else
    status=$?
    if [ "$status" -ne 1 ]; then
      log_join_membership
      error_exit "Cannot safely join member: membership unavailable or identity conflict"
      return 1
    fi
  fi

  if exec_etcdctl "$leader_endpoint:2379" member add "$KB_JOIN_MEMBER_POD_NAME" --peer-urls="$peer_url"; then
    log "Member $KB_JOIN_MEMBER_POD_NAME joined cluster via leader $leader_endpoint"
    return 0
  fi

  # The server may have committed the add despite an error reaching this runner.
  log "Member add failed; checking whether the target was registered"
  if check_join_member "$leader_endpoint:2379" "$peer_url"; then
    log "Member $KB_JOIN_MEMBER_POD_NAME registration confirmed after add error"
    return 0
  fi
  log_join_membership
  error_exit "Failed to join member: registration could not be confirmed"
  return 1
}

# Shellspec magic
setup_shellspec

# main
load_common_library
add_member
