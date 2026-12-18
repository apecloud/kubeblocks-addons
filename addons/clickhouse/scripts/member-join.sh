#!/bin/bash
set -ox pipefail
source /scripts/common.sh

function server_is_ok() {
	local pod_fqdn="$1"
	ch_query "$pod_fqdn" "show databases"
	return $?
}

# Decode a single TabSeparated field in place after splitting rows and columns.
# Command substitution would strip trailing newlines from the decoded value.
function ch_unescape_tsv() {
	local _rest=${!1} _out='' _esc
	[[ "$_rest" == *\\* ]] || return 0
	while [[ "$_rest" == *\\* ]]; do
		_out+=${_rest%%\\*}
		_rest=${_rest#*\\}
		_esc=${_rest:0:1}
		case "$_esc" in
			\\|\') _out+=$_esc ;;
			t) _out+=$'\t' ;;
			n) _out+=$'\n' ;;
			r) _out+=$'\r' ;;
			b) _out+=$'\b' ;;
			f) _out+=$'\f' ;;
			0) return 1 ;; # Bash cannot store NUL.
			*) _out+="\\$_esc" ;;
		esac
		_rest=${_rest:1}
	done
	printf -v "$1" '%s' "$_out$_rest"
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
		ch_unescape_tsv db || return 1
		[[ -n "$db" ]] || continue
		db_sql="SELECT count() FROM system.databases WHERE name=$(ch_literal "$db")"
		if target_has "$db_sql"; then
			continue
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
		create_query=$(ch_query "$pod_fqdn" "SHOW CREATE DATABASE $(ch_ident "$db") FORMAT TabSeparatedRaw") || return 1
		echo "create database sql: $create_query"
		ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$create_query;"
		target_has "$db_sql" || { echo "Database ${db} create failed"; return 1; }
	done 3<<<"$dbs"
	return 0
}

function drop_stale_replica() {
	local pod_fqdn db table uuid row replica_table zk_path active
	pod_fqdn="$1"
	db="$2"
	table="$3"
	uuid="$4"
	row=$(ch_query "$pod_fqdn" "SELECT table, zookeeper_path FROM system.replicas WHERE database=$(ch_literal "$db") AND table IN ($(ch_literal "$table"),$(ch_literal ".inner_id.$uuid"))") || return 1
	if [[ -z "$row" || "$row" == *$'\n'* || "$row" == *$'\t'*$'\t'* ]]; then
		echo "Expected one replica path for $db.$table"
		return 1
	fi
	IFS=$'\t' read -r replica_table zk_path <<<"$row"
	ch_unescape_tsv replica_table || return 1
	ch_unescape_tsv zk_path || return 1
	if [[ -z "$replica_table" || "$zk_path" != /* || "$zk_path" == *"'"* || "$zk_path" == *$'\t'* || "$zk_path" == *$'\n'* ]]; then
		echo "Invalid replica path for $db.$table"
		return 1
	fi
	active=$(ch_query "$pod_fqdn" "SELECT count() FROM system.zookeeper WHERE path=$(ch_literal "$zk_path/replicas/$KB_JOIN_MEMBER_POD_NAME") AND name='is_active'") || return 1
	if [[ "$active" != 0 ]]; then
		echo "Cannot confirm replica $KB_JOIN_MEMBER_POD_NAME is inactive for $db.$replica_table"
		return 1
	fi
	ch_query "$pod_fqdn" "SYSTEM DROP REPLICA $(ch_literal "$KB_JOIN_MEMBER_POD_NAME") FROM TABLE $(ch_ident "$db").$(ch_ident "$replica_table")" || return 1
}

function create_tables() {
	pod_fqdn="$1"
	echo "Creating tables..."
	local rows database table uuid table_sql query inner_uuid
	rows=$(ch_query "$pod_fqdn" "SELECT database,name, uuid FROM system.tables WHERE database NOT IN ('system', 'INFORMATION_SCHEMA','information_schema') order by dependencies_table desc") || return 1
	while IFS=$'\t' read -r database table uuid <&3; do
		ch_unescape_tsv database || return 1
		ch_unescape_tsv table || return 1
		ch_unescape_tsv uuid || return 1
		[[ -n "$database" ]] || continue
		if [[ "$table" == *".inner_id."* ]] || [[ "$table" == *".inner."* ]]; then
			echo "Skip inner table: $table"
			continue
		fi
		table_sql="SELECT count() FROM system.tables WHERE database=$(ch_literal "$database") AND name=$(ch_literal "$table")"
		if target_has "$table_sql"; then
			continue
		elif [[ $? -eq 2 ]]; then
			return 1
		fi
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
		echo "create table sql: $query"
		ch_query "${KB_JOIN_MEMBER_POD_FQDN}" "$query;"
		if [[ $? -eq 253 ]]; then
			if target_has "$table_sql"; then
				continue
			elif [[ $? -eq 2 ]]; then
				return 1
			fi
			echo "Replicas already exists, will drop the replica"
			drop_stale_replica "$pod_fqdn" "$database" "$table" "$uuid" || return 1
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
