#!/bin/bash
set -euo pipefail

# The entrypoint runs this hook as mysql before accepting Galera peers.
SST_INIT_SQL="${SST_INIT_SQL:-/run/mariadb-sst/init-sst-user.sql}"
trap 'rm -f "${SST_INIT_SQL}"' EXIT
[ -f "${SST_INIT_SQL}" ] || exit 0

MYSQL_PWD="${MARIADB_ROOT_PASSWORD:-}" mariadb --protocol=socket --skip-print-query-on-error \
  ${SST_INIT_SOCKET:+-S "${SST_INIT_SOCKET}"} -uroot < "${SST_INIT_SQL}"
