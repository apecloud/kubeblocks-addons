#!/bin/bash
set -exo pipefail
source /scripts/common.sh

new_member_fqdn="$KB_JOIN_MEMBER_POD_FQDN"
new_member_name="$KB_JOIN_MEMBER_POD_NAME"

# 1. Find leader from existing members
leader_fqdn=$(find_leader "$CH_KEEPER_POD_FQDN_LIST")
if [[ -z "$leader_fqdn" ]]; then
	echo "ERROR: Could not find keeper leader"
	exit 1
fi

# 2. Extract ordinal from pod name and calculate server ID
pod_ordinal=$(extract_ordinal_from_pod_name "$new_member_name")
server_id=$((pod_ordinal + 1))
echo "INFO: Pod ordinal: $pod_ordinal, Server ID: $server_id"

# 3. Check if member already exists
config=$(get_config "$leader_fqdn")
if echo "$config" | grep -q "$new_member_fqdn"; then
	echo "INFO: Member $new_member_fqdn already exists in configuration"
	exit 0
fi

# 4. Add member and verify join with retry
# The client TLS setting can differ from the persisted Raft transport.
keeper_raft_port=$(awk -F';' '/^server\.[0-9]+=/ {sub(/^.*:/, "", $1); print $1}' <<<"$config" | sort -u)
if [[ ! "$keeper_raft_port" =~ ^[0-9]+$ ]] || (( keeper_raft_port < 1 || keeper_raft_port > 65535 )); then
	echo "ERROR: Expected one common Raft port in Keeper membership" >&2
	exit 1
fi
new_server_config="server.${server_id}=${new_member_fqdn}:${keeper_raft_port};participant;1"

retry_keeper_operation \
	"keeper_run '$leader_fqdn' 'reconfig add \"$new_server_config\"'" \
	"echo \"\$(get_config '$leader_fqdn')\" | grep -q '$new_member_fqdn' && { mode=\$(get_mode '$new_member_fqdn'); [[ \"\$mode\" == \"follower\" ]] || [[ \"\$mode\" == \"observer\" ]]; }"

echo "INFO: Member join completed successfully"
