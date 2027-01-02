#!/bin/bash
# Readiness only. Never use a backend outage to restart the proxy.
set -eu

listener_ready() {
  # 6033 in hex. Avoid generating failed client handshakes.
  local file
  for file in /proc/net/tcp /proc/net/tcp6; do
    [[ -r "$file" ]] || continue
    grep -Eq '^[[:space:]]*[0-9]+: [[:xdigit:]]+:1791 [^ ]+ 0A ' "$file" && return 0
  done
  return 1
}

writer() {
  MYSQL_PWD="${PROXYSQL_ADMIN_PASSWORD:?}" mysql --no-defaults -NB --connect-timeout=1 \
    -h127.0.0.1 -P6032 -uadmin -e "
    SELECT hostname FROM runtime_mysql_servers
    WHERE hostgroup_id=1 AND status='ONLINE' AND port=3306
      AND (SELECT COUNT(*) FROM runtime_mysql_servers
           WHERE hostgroup_id=1 AND status='ONLINE')=1
      AND EXISTS (SELECT 1 FROM runtime_mysql_group_replication_hostgroups
                  WHERE active=1 AND writer_hostgroup=1 AND max_writers=1)
      AND EXISTS (SELECT 1 FROM runtime_mysql_query_rules
                  WHERE rule_id=1 AND active=1 AND destination_hostgroup=1 AND apply=1)
    UNION ALL
    SELECT 'non-mgr' WHERE EXISTS (
      SELECT 1 FROM runtime_mysql_replication_hostgroups WHERE writer_hostgroup=1)
      AND NOT EXISTS (SELECT 1 FROM runtime_mysql_group_replication_hostgroups)"
}

check_writer() {
  local addr primary again
  addr=$(writer) || return 1
  [[ "$addr" != non-mgr ]] || return 0
  [[ "$addr" =~ ^[a-z0-9-]+([.][a-z0-9-]+)+$ ]] || return 1
  [[ ",${MYSQL_FQDNS:?}," == *",$addr,"* ]] || return 1
  [[ "${BACKEND_TLS_ENABLED:?}" == false ]] || return 1
  primary=$(MYSQL_PWD="${PROXYSQL_MONITOR_PASSWORD:?}" mysql --no-defaults -NB \
    --connect-timeout=1 -h"$addr" -P3306 -uproxysql -e "
    SELECT @@hostname FROM performance_schema.replication_group_members
    WHERE MEMBER_ID=@@server_uuid AND MEMBER_STATE='ONLINE' AND MEMBER_ROLE='PRIMARY'
      AND @@global.read_only=0 AND @@global.super_read_only=0
      AND (SELECT COUNT(*) FROM performance_schema.replication_group_members
           WHERE MEMBER_STATE='ONLINE' AND MEMBER_ROLE='PRIMARY')=1") || return 1
  [[ "$primary" == "${addr%%.*}" ]] || return 1
  again=$(writer) || return 1
  [[ "$again" == "$addr" ]]
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  listener_ready
  check_writer
fi
