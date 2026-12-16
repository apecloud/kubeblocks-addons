#!/bin/bash
set -ox pipefail
source /scripts/common.sh

function server_is_ok() {
	local pod_fqdn="$1"
	ch_query "$pod_fqdn" "show databases"
	return $?
}

function ch_ident() {
	local value=${1//\\/\\\\}
	value=${value//\`/\\\`}
	printf "\`%s\`" "$value"
}

function ch_literal() {
	local value=${1//\\/\\\\}
	value=${value//\'/\\\'}
	printf "'%s'" "$value"
}

function ch_count() {
	local count
	count=$(ch_query "$1" "$2") || return 1
	[[ "$count" =~ ^[0-9]+$ ]] || return 1
	echo "$count"
}

# Existence checks return 0 for present, 1 for absent and 2 for unknown.
function target_database_exists() {
	local count
	count=$(ch_count "$KB_JOIN_MEMBER_POD_FQDN" "SELECT count() FROM system.databases WHERE name=$(ch_literal "$1")") || return 2
	case "$count" in
		1) return 0 ;;
		0) return 1 ;;
		*) return 2 ;;
	esac
}

function target_table_exists() {
	local count
	count=$(ch_count "$KB_JOIN_MEMBER_POD_FQDN" "SELECT count() FROM system.tables WHERE database=$(ch_literal "$1") AND name=$(ch_literal "$2")") || return 2
	case "$count" in
		1) return 0 ;;
		0) return 1 ;;
		*) return 2 ;;
	esac
}

function ensure_database() {
	local donor="$1" db="$2" query
	if target_database_exists "$db"; then
		return 0
	elif [[ $? -eq 2 ]]; then
		return 1
	fi

	query=$(ch_query "$donor" "SHOW CREATE DATABASE $(ch_ident "$db") FORMAT TabSeparatedRaw") || return 1
	# A concurrent join or a lost reply can leave the database present despite an error.
	ch_query "$KB_JOIN_MEMBER_POD_FQDN" "$query;" || :
	target_database_exists "$db" || return 1
}

function build_table_query() {
	local pod_fqdn="$1" database="$2" table="$3" uuid="$4" query inner_uuid
	query=$(ch_query "$pod_fqdn" "SHOW CREATE TABLE $(ch_ident "$database").$(ch_ident "$table") FORMAT TabSeparatedRaw") || return 1
	if [[ "$query" == *"CREATE MATERIALIZED VIEW"* ]]; then
		inner_uuid=$(ch_query "$pod_fqdn" "SELECT uuid FROM system.tables WHERE database = $(ch_literal "$database") AND name = $(ch_literal ".inner_id.$uuid")") || return 1
		query=$(echo "$query" | sed "s/MATERIALIZED VIEW ${database}.${table}/MATERIALIZED VIEW ${database}.${table} UUID '${uuid}' TO INNER UUID '${inner_uuid}'/")
	elif [[ "$query" == *"CREATE LIVE VIEW"* ]]; then
		query="SET allow_experimental_live_view = 1;${query};"
	elif [[ "$query" == *"CREATE WINDOW VIEW"* ]]; then
		query=$(echo "$query" | sed "s/WINDOW VIEW ${database}.${table}/WINDOW VIEW ${database}.${table} UUID '${uuid}'/")
		query="SET allow_experimental_window_view = 1;set allow_experimental_analyzer=0;${query};"
	elif [[ "$query" == *"{uuid}"* ]]; then
		# https://github.com/ClickHouse/ClickHouse/pull/59908
		# replace CREATE TABLE database.table to CREATE TABLE database.table UUID 'uuid'
		# for older version: replace uuid
		query=$(echo "$query" | sed "s/{uuid}/${uuid}/")
	fi
	printf '%s\n' "$query"
}

function drop_stale_replica() {
	local donor="$1" db="$2" table="$3" uuid="$4"
	local row replica_table zk_path active
	row=$(ch_query "$donor" "SELECT table, zookeeper_path FROM system.replicas WHERE database=$(ch_literal "$db") AND table IN ($(ch_literal "$table"),$(ch_literal ".inner_id.$uuid"))") || return 1
	if [[ -z "$row" || "$row" == *$'\n'* ]]; then
		echo "ERROR: expected exactly one replica path for $db.$table" >&2
		return 1
	fi
	IFS=$'\t' read -r replica_table zk_path <<<"$row"
	if [[ -z "$replica_table" || "$zk_path" != /* || "$zk_path" == *"'"* || "$zk_path" == *$'\t'* ]]; then
		echo "ERROR: invalid replica path for $db.$table" >&2
		return 1
	fi

	active=$(ch_count "$donor" "SELECT count() FROM system.zookeeper WHERE path=$(ch_literal "$zk_path/replicas/$KB_JOIN_MEMBER_POD_NAME") AND name='is_active'") || return 1
	if [[ "$active" != 0 ]]; then
		echo "ERROR: replica $KB_JOIN_MEMBER_POD_NAME is active for $db.$replica_table" >&2
		return 1
	fi
	ch_query "$donor" "SYSTEM DROP REPLICA $(ch_literal "$KB_JOIN_MEMBER_POD_NAME") FROM TABLE $(ch_ident "$db").$(ch_ident "$replica_table")" || return 1
}

function ensure_table() {
	local donor="$1" db="$2" table="$3" uuid="$4" query rc=0
	if target_table_exists "$db" "$table"; then
		return 0
	elif [[ $? -eq 2 ]]; then
		return 1
	fi

	query=$(build_table_query "$donor" "$db" "$table" "$uuid") || return 1
	ch_query "$KB_JOIN_MEMBER_POD_FQDN" "$query;" || rc=$?
	if [[ $rc -eq 253 ]]; then
		# A concurrent join may have created the table since our first check.
		if target_table_exists "$db" "$table"; then
			return 0
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
		drop_stale_replica "$donor" "$db" "$table" "$uuid" || return 1
		ch_query "$KB_JOIN_MEMBER_POD_FQDN" "$query;" || return 1
	fi
	target_table_exists "$db" "$table" || return 1
}

function create_databases() {
	local donor="$1" rows db
	rows=$(ch_query "$donor" "select name from system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA','information_schema')") || return 1
	while IFS=$'\t' read -r db <&3; do
		[[ -n "$db" ]] || continue
		ensure_database "$donor" "$db" || return 1
	done 3<<<"$rows"
}

function create_tables() {
	local donor="$1" rows database table uuid
	rows=$(ch_query "$donor" "SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc") || return 1
	while IFS=$'\t' read -r database table uuid <&3; do
		[[ -n "$database" && "$table" != .inner* ]] || continue
		ensure_table "$donor" "$database" "$table" "$uuid" || return 1
	done 3<<<"$rows"
}

function pick_donor() {
	local pod_fqdn has_self=false has_peer=false
	local -a pods
	IFS=',' read -ra pods <<<"$CLICKHOUSE_POD_FQDN_LIST"
	for pod_fqdn in "${pods[@]}"; do
		pod_fqdn=${pod_fqdn%:*}
		[[ -n "$pod_fqdn" ]] || continue
		if [[ "$pod_fqdn" == "$KB_JOIN_MEMBER_POD_FQDN" || "$pod_fqdn" == "${KB_JOIN_MEMBER_POD_NAME}."* ]]; then
			has_self=true
			continue
		fi
		has_peer=true
		if server_is_ok "$pod_fqdn" >/dev/null; then
			echo "$pod_fqdn"
			return 0
		fi
	done
	if [[ "$has_peer" == true ]]; then
		echo "ERROR: no healthy peer to sync from" >&2
	elif [[ "$has_self" == true ]]; then
		return 3
	else
		echo "ERROR: CLICKHOUSE_POD_FQDN_LIST is empty" >&2
	fi
	return 1
}

function member_join() {
	local donor rc=0
	if ! server_is_ok "$KB_JOIN_MEMBER_POD_FQDN" >/dev/null; then
		echo "ERROR: joining server $KB_JOIN_MEMBER_POD_FQDN is not healthy" >&2
		return 1
	fi
	donor=$(pick_donor) || rc=$?
	if [[ $rc -eq 3 ]]; then
		echo "INFO: no peer to sync from"
		return 0
	elif [[ $rc -ne 0 ]]; then
		return 1
	fi

	if ! create_databases "$donor"; then
		echo "ERROR: failed to sync databases from $donor" >&2
		return 1
	fi
	if ! create_tables "$donor"; then
		echo "ERROR: failed to sync tables from $donor" >&2
		return 1
	fi
}

# main
member_join
