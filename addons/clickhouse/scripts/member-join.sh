#!/bin/bash
set -ox pipefail
source /scripts/common.sh

function server_is_ok() {
	local pod_fqdn="$1"
	ch_query "$pod_fqdn" "show databases"
	return $?
}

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
	pod_fqdn="$1"
	echo "Creating databases..."
	local dbs db db_sql create_query
	dbs=$(ch_query "$pod_fqdn" "select name from system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA','information_schema')") || return 1
	while IFS= read -r db <&3; do
		[[ -n "$db" ]] || continue
		db_sql="SELECT count() FROM system.databases WHERE name='${db}'"
		if target_has "$db_sql"; then
			continue
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
		create_query=$(ch_query "$pod_fqdn" "SHOW CREATE DATABASE ${db} FORMAT TabSeparatedRaw") || return 1
		echo "create database sql: $create_query"
		ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$create_query;"
		target_has "$db_sql" || { echo "Database ${db} create failed"; return 1; }
	done 3<<<"$dbs"
	return 0
}

function create_tables() {
	pod_fqdn="$1"
	echo "Creating tables..."
	local rows database table uuid table_sql query inner_uuid
	rows=$(ch_query "$pod_fqdn" "SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc") || return 1
	while IFS=$'\t' read -r database table uuid <&3; do
		[[ -n "$database" ]] || continue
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
		if [[ $? -eq 253 ]]; then
			if target_has "$table_sql"; then
				continue
			elif [[ $? -eq 2 ]]; then
				return 1
			fi
			echo "Replicas already exists, will drop the replica"
			ch_query "$pod_fqdn" "SYSTEM DROP REPLICA '${KB_JOIN_MEMBER_POD_NAME}' FROM TABLE ${database}.${table}" || return 1
			ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$query;" || return 1
		fi
		target_has "$table_sql" || { echo "Table ${database}.${table} create failed"; return 1; }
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
		[[ -z "$pod_fqdn" ]] && continue
		if [[ "$pod_fqdn" == "$KB_JOIN_MEMBER_POD_FQDN" || "$pod_fqdn" == "${KB_JOIN_MEMBER_POD_NAME}."* ]]; then
			echo "Skipping new member pod: $pod_fqdn"
			has_self=true
			continue
		fi
		has_peer=true
		if server_is_ok "$pod_fqdn"; then
			echo "Server $pod_fqdn is OK"
		else
			echo "Server $pod_fqdn is not OK, skipping..."
			continue
		fi
		create_databases "$pod_fqdn" || return $?
		create_tables "$pod_fqdn" || return $?
		return 0
	done

	if [[ "$has_peer" == true ]]; then
		echo "No healthy peer found"
		return 1
	fi
	if [[ "$has_self" == true ]]; then
		echo "No peer to sync from, only the joining member is listed"
		return 0
	fi
	echo "CLICKHOUSE_POD_FQDN_LIST is empty"
	return 1
}

# main
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then member_join; fi
