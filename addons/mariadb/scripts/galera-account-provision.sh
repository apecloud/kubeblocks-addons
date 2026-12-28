#!/bin/sh
set -eu

# Rotate local Galera SST credentials on every pod (targetPodSelector: All).
# Executed inside kbagent using the MariaDB engine image mapped in ComponentVersion.

if [ "${KB_ACCOUNT_NAME:-}" != "kb_sst" ] || [ "${KB_ACCOUNT_STATEMENT:-}" != "update" ]; then
  echo "Galera account provision: unsupported account '${KB_ACCOUNT_NAME:-}' or statement '${KB_ACCOUNT_STATEMENT:-}'" >&2
  exit 1
fi

if [ -z "${MARIADB_ROOT_USER:-}" ] || [ -z "${MARIADB_ROOT_PASSWORD:-}" ] || [ -z "${KB_ACCOUNT_PASSWORD:-}" ]; then
  echo "Galera account provision: missing required root or kb_sst credentials" >&2
  exit 1
fi

LC_ALL=C
case "${KB_ACCOUNT_PASSWORD}" in
  *[[:space:]]*|*[[:cntrl:]]*|*'#'*|*';'*|*\\*|*"'"*|*'"'*|*'`'*)
    echo "Galera account provision: invalid kb_sst password characters" >&2
    exit 1
    ;;
esac

SST_RUN_DIR="${SST_RUN_DIR:-/run/mariadb-sst}"
if [ -e "${SST_RUN_DIR}/.sst-user-reconciling" ]; then
  echo "Galera account provision: startup SST account reconciliation in progress; deferring rotation" >&2
  exit 1
fi

MARIADB_CLI="${GALERA_ACCOUNT_PROVISION_CLI:-}"
if [ -z "${MARIADB_CLI}" ]; then
  if command -v mariadb >/dev/null 2>&1; then
    MARIADB_CLI="mariadb"
  elif [ -x /tools/mysql-client/bin/mariadb ]; then
    MARIADB_CLI="/tools/mysql-client/bin/mariadb"
  else
    echo "Galera account provision: mariadb client binary not found" >&2
    exit 1
  fi
fi

TIMEOUT_SEC="${GALERA_ACCOUNT_PROVISION_TIMEOUT:-5}"
HOST="${GALERA_ACCOUNT_PROVISION_HOST:-127.0.0.1}"
PORT="${GALERA_ACCOUNT_PROVISION_PORT:-3306}"

sst_method="$(
  MYSQL_PWD="${MARIADB_ROOT_PASSWORD}" timeout "${TIMEOUT_SEC}" "${MARIADB_CLI}" \
    --protocol=tcp -h"${HOST}" -P"${PORT}" -u"${MARIADB_ROOT_USER}" -N -s \
    -e "SET SESSION wsrep_on=OFF; SELECT @@GLOBAL.wsrep_sst_method;"
)" || {
  echo "Galera account provision: failed to query wsrep_sst_method on local node" >&2
  exit 1
}

case "${sst_method}" in
  ""|*[[:space:]]*)
    echo "Galera account provision: invalid or empty wsrep_sst_method from local node" >&2
    exit 1
    ;;
esac

{
  printf '%s\n' \
    "SET SESSION wsrep_on=OFF;" \
    "SET SESSION sql_log_bin=0;" \
    "SET SESSION sql_log_off=1;" \
    "SET SESSION slow_query_log=0;" \
    "CREATE USER IF NOT EXISTS 'kb_sst'@'localhost' IDENTIFIED BY '${KB_ACCOUNT_PASSWORD}';" \
    "ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY '${KB_ACCOUNT_PASSWORD}';" \
    "ALTER USER 'kb_sst'@'localhost' ACCOUNT UNLOCK;" \
    "GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';" \
    "FLUSH PRIVILEGES;"
  if [ "${sst_method}" = "mariabackup" ]; then
    printf '%s\n' "SET GLOBAL wsrep_sst_auth = 'kb_sst:${KB_ACCOUNT_PASSWORD}';"
  fi
} | MYSQL_PWD="${MARIADB_ROOT_PASSWORD}" timeout "${TIMEOUT_SEC}" "${MARIADB_CLI}" \
  --protocol=tcp --skip-print-query-on-error -h"${HOST}" -P"${PORT}" -u"${MARIADB_ROOT_USER}"
