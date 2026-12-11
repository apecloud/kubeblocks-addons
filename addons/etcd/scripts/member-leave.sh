#!/bin/bash
set -exo pipefail

# shellcheck disable=SC1091
. "/scripts/common.sh"

# Print the unique matching ID, or nothing if absent. An unreadable or
# conflicting membership must never be treated as absence.
get_leave_member_id() {
  local members
  members=$(exec_etcdctl "$1:2379" --dial-timeout=3s --command-timeout=5s member list -w simple) || return 1
  awk -F ', ' -v name="$KB_LEAVE_MEMBER_POD_NAME" -v peer="$2" -v removed_id="${3:-}" '
    function valid_urls(field, urls, n, i) {
      n = split(field, urls, ",")
      for (i = 1; i <= n; i++)
        if (urls[i] !~ /^https?:\/\/([[:alnum:]_.-]+|\[[[:xdigit:].:]+\])(:[0-9]+)?$/) return 0
      return n > 0
    }
    NF != 6 || $1 !~ /^[1-9a-f][0-9a-f]*$/ || length($1) > 16 || seen["id:" $1]++ ||
      ($2 != "started" && $2 != "unstarted") || (($2 == "unstarted") != ($3 == "")) ||
      !valid_urls($4) || ($5 != "" && !valid_urls($5)) || $6 !~ /^(true|false)$/ { exit 1 }
    index("," $4 ",", "," peer ",") {
      if (id != "" || ($3 != "" && $3 != name)) exit 1
      id = $1
      next
    }
    $3 == name || ("id:" $1 == "id:" removed_id) { exit 1 }
    END { if (id != "") print id }
  ' <<< "$members"
}

member_leave() {
  local leaver_endpoint leader_endpoint peer_protocol peer_url etcd_id remaining_id
  [ -n "$KB_LEAVE_MEMBER_POD_NAME" ] && [ -n "$LEADER_POD_FQDN" ] || error_exit "Missing leaving pod name or leader"
  leaver_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "$KB_LEAVE_MEMBER_POD_NAME" "$KB_LEAVE_MEMBER_POD_FQDN")
  [ -z "$leaver_endpoint" ] && error_exit "Leave member pod endpoint is empty"
  leader_endpoint=$(get_endpoint_adapt_lb "$PEER_ENDPOINT" "${LEADER_POD_FQDN%%.*}" "$LEADER_POD_FQDN")
  [ -n "$leader_endpoint" ] || error_exit "Leader endpoint is empty"
  peer_protocol=$(get_protocol "initial-advertise-peer-urls")
  peer_url="$peer_protocol://$leaver_endpoint:2380"

  etcd_id=$(get_leave_member_id "$leader_endpoint" "$peer_url") || error_exit "Cannot identify leaving member via $leader_endpoint"
  if [ -z "$etcd_id" ]; then
    log "Member $KB_LEAVE_MEMBER_POD_NAME already absent"
    return 0
  fi

  log "Removing member $etcd_id via leader $leader_endpoint"
  exec_etcdctl "$leader_endpoint:2379" --dial-timeout=3s --command-timeout=5s member remove "$etcd_id" ||
    log "Member remove returned an error; checking membership"
  remaining_id=$(get_leave_member_id "$leader_endpoint" "$peer_url" "$etcd_id") || error_exit "Cannot confirm removal via $leader_endpoint"
  [ -z "$remaining_id" ] || error_exit "Member $KB_LEAVE_MEMBER_POD_NAME is still present"
  log "Member $KB_LEAVE_MEMBER_POD_NAME left cluster"
}

# Shellspec magic
setup_shellspec

# main
load_common_library
member_leave
