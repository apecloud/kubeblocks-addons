#!/bin/bash
set -ox pipefail
source /scripts/common.sh

function server_is_ok() {
	local pod_fqdn="$1"
	ch_query "$pod_fqdn" "show databases"
	return $?
}

# Return 0 for present, 1 for absent and 2 if the query cannot confirm either.
function target_has() {
	local count
	count=$(ch_query "$KB_JOIN_MEMBER_POD_FQDN" "$1") || return 2
	case "$count" in
		1) return 0 ;;
		0) return 1 ;;
		*) return 2 ;;
	esac
}

function create_databases() {
	local pod_fqdn="$1" dbs db db_sql create_query
	echo "Creating databases..."
	dbs=$(ch_query "$pod_fqdn" "select name from system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA','information_schema')") || return 1
	while IFS= read -r db <&3; do
		[[ -n "$db" ]] || continue
		if [[ "$db" =~ [[:space:]] ]]; then
			echo "Whitespace in database name '$db' is not supported yet (see CLIC-4)"
			return 1
		fi
		db_sql="SELECT count() FROM system.databases WHERE name='${db}'"
		if target_has "$db_sql"; then
			continue
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
		create_query=$(ch_query "$pod_fqdn" "SHOW CREATE DATABASE ${db} FORMAT TabSeparatedRaw") || return 1
		echo "create database sql: $create_query"
		ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$create_query;"
		if ! target_has "$db_sql"; then
			echo "Failed to verify database $db after CREATE"
			return 1
		fi
	done 3<<<"$dbs"
	return 0
}

function drop_stale_replica() {
	local pod_fqdn db table uuid row replica_table zk_path active
	pod_fqdn="$1"
	db="$2"
	table="$3"
	uuid="$4"
	row=$(ch_query "$pod_fqdn" "SELECT table, zookeeper_path FROM system.replicas WHERE database='${db}' AND table IN ('${table}','.inner_id.${uuid}')") || return 1
	if [[ -z "$row" || "$row" == *$'\n'* || "$row" == *$'\t'*$'\t'* ]]; then
		echo "Expected one replica path for $db.$table"
		return 1
	fi
	IFS=$'\t' read -r replica_table zk_path <<<"$row"
	if [[ -z "$replica_table" || "$zk_path" != /* || "$zk_path" == *"'"* || "$zk_path" == *$'\t'* ]]; then
		echo "Invalid replica path for $db.$table"
		return 1
	fi
	active=$(ch_query "$pod_fqdn" "SELECT count() FROM system.zookeeper WHERE path='${zk_path}/replicas/${KB_JOIN_MEMBER_POD_NAME}' AND name='is_active'") || return 1
	if [[ "$active" != 0 ]]; then
		echo "Cannot confirm replica $KB_JOIN_MEMBER_POD_NAME is inactive for $db.$replica_table"
		return 1
	fi
	ch_query "$pod_fqdn" "SYSTEM DROP REPLICA '${KB_JOIN_MEMBER_POD_NAME}' FROM TABLE \`${db}\`.\`${replica_table}\`" || return 1
}

function create_tables() {
	local pod_fqdn="$1" rows database table uuid table_sql query inner_uuid rc
	echo "Creating tables..."
	rows=$(ch_query "$pod_fqdn" "SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc") || return 1
	while IFS=$'\t' read -r database table uuid <&3; do
		[[ -n "$database" ]] || continue
		if [[ "$database" =~ [[:space:]] || "$table" =~ [[:space:]] ]]; then
			echo "Whitespace in database or table name '$database.$table' is not supported yet (see CLIC-4)"
			return 1
		fi
		if [[ "$table" == *".inner_id."* ]] || [[ "$table" == *".inner."* ]]; then
			echo "Skip inner table: $table"
			continue
		fi
		table_sql="SELECT count() FROM system.tables WHERE database='${database}' AND name='${table}'"
		if target_has "$table_sql"; then
			continue
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
		query=$(ch_query "$pod_fqdn" "SHOW CREATE TABLE ${database}.${table} FORMAT TabSeparatedRaw") || return 1
		if [[ "$query" == *"CREATE MATERIALIZED VIEW"* ]]; then
			inner_uuid=$(ch_query "$pod_fqdn" "SELECT uuid FROM system.tables WHERE database = '${database}' AND name = '.inner_id.${uuid}'") || return 1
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
		echo "create table sql: $query"
		ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$query;"
		rc=$?
		if [[ $rc -eq 253 ]]; then
			# A concurrent join may already have created the table.
			if target_has "$table_sql"; then
				continue
			elif [[ $? -eq 2 ]]; then
				return 1
			fi
			echo "Replicas already exists, will drop the replica"
			drop_stale_replica "$pod_fqdn" "$database" "$table" "$uuid" || return 1
			ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$query;" || return 1
		fi
		if ! target_has "$table_sql"; then
			echo "Failed to verify table $database.$table after CREATE"
			return 1
		fi
	done 3<<<"$rows"
	return 0
}

function member_join() {
	local pod_fqdn has_self=false has_peer=false
	if server_is_ok "${KB_JOIN_MEMBER_POD_FQDN}"; then
		echo "Server ${KB_JOIN_MEMBER_POD_NAME} is OK"
	else
		echo "Server ${KB_JOIN_MEMBER_POD_NAME} is not OK"
		return 1
	fi

	for pod_fqdn in $(echo "$CLICKHOUSE_POD_FQDN_LIST" | tr ',' '\n'); do
		pod_fqdn=${pod_fqdn%:*}
		if [[ "$pod_fqdn" == "$KB_JOIN_MEMBER_POD_FQDN" || "$pod_fqdn" == "${KB_JOIN_MEMBER_POD_NAME}."* ]]; then
			has_self=true
			echo "Skipping new member pod: $pod_fqdn"
			continue
		fi
		has_peer=true
		if server_is_ok "$pod_fqdn"; then
			echo "Server $pod_fqdn is OK"
		else
			echo "Server $pod_fqdn is not OK, skipping..."
			continue
		fi
		create_databases "$pod_fqdn" || return 1
		create_tables "$pod_fqdn" || return 1
		return 0
	done
	if [[ "$has_peer" == true ]]; then
		echo "no healthy peer"
		return 1
	elif [[ "$has_self" == true ]]; then
		echo "no peer to sync from"
		return 0
	fi
	echo "CLICKHOUSE_POD_FQDN_LIST is empty"
	return 1
}

# main
member_join
