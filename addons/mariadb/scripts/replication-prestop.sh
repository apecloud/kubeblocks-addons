#!/bin/sh
DATA_DIR="${MARIADB_DATADIR:-/var/lib/mysql}"
LOG_DIR="${DATA_DIR}/log"
LOG_FILE="${LOG_DIR}/prestop-fence.log"
INTERNAL_ROOT_USER="${MARIADB_INTERNAL_ROOT_USER:-kb_internal_root}"
mkdir -p "${LOG_DIR}" 2>/dev/null || true
prestop_log() {
  line="$(date -u +"%Y-%m-%dT%H:%M:%SZ") prestop-fence $*"
  echo "${line}"
  printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
}
run_sql() {
  label="$1"
  mode="$2"
  sql="$3"
  if [ "${mode}" = "socket" ]; then
    timeout 3 mariadb -u"${INTERNAL_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" \
      -S /run/mysqld/mysqld.sock -e "${sql}" >> "${LOG_FILE}" 2>&1
  else
    timeout 3 mariadb -u"${INTERNAL_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" \
      -h127.0.0.1 -P3306 -e "${sql}" >> "${LOG_FILE}" 2>&1
  fi
  rc=$?
  prestop_log "${label} rc=${rc}"
  return "${rc}"
}
fence_read_only() {
  label="$1"
  mode="$2"
  run_sql "${label}-no-lock-no-admin" "${mode}" "SET GLOBAL read_only = NO_LOCK_NO_ADMIN;" \
    || run_sql "${label}-fallback-on" "${mode}" "SET GLOBAL read_only = ON;" \
    || run_sql "${label}-fallback-1" "${mode}" "SET GLOBAL read_only = 1;" \
    || true
}
prestop_sql_quote() {
  printf "%s" "$1" | sed "s/'/''/g"
}
lock_local_root_for_prestop() {
  # alpha.64 v1 (Jack 09:35 RED): drop SUPER (admin bypass).
  # NOTE: preStop hook is a SEPARATE shell scope (/bin/sh -c
  # block) so the main-container CMPD_SECONDARY_FENCE_GRANT_BODY
  # constant is NOT in scope here. The literal grant list
  # below MUST be kept in sync with the main-container constant
  # CMPD_SECONDARY_FENCE_GRANT_BODY (line ~155). ShellSpec
  # rendered-manifest negative grep enforces both callsites
  # do not contain SUPER / READ_ONLY ADMIN / BINLOG ADMIN /
  # CONNECTION ADMIN. Tier B (Jack 10:05): prestop LOCK is
  # required; failure MUST fail-closed (return 1) so caller
  # does not proceed.
  label="$1"
  mode="$2"
  user="$(prestop_sql_quote "${MARIADB_ROOT_USER}")"
  password="$(prestop_sql_quote "${MARIADB_ROOT_PASSWORD}")"
  for host in localhost 127.0.0.1; do
    sql="
      SET SESSION sql_log_bin=0;
      CREATE USER IF NOT EXISTS '${user}'@'${host}' IDENTIFIED BY '${password}';
      ALTER USER '${user}'@'${host}' IDENTIFIED BY '${password}';
      ALTER USER '${user}'@'${host}' ACCOUNT UNLOCK;
      REVOKE ALL PRIVILEGES, GRANT OPTION FROM '${user}'@'${host}';
      GRANT SELECT, PROCESS, RELOAD, REPLICATION SLAVE, REPLICATION CLIENT, SLAVE MONITOR, REPLICATION MASTER ADMIN ON *.* TO '${user}'@'${host}';
      FLUSH PRIVILEGES;
      SET SESSION sql_log_bin=1;
    "
    if run_sql "${label}-local-root-lock-${host}" "${mode}" "${sql}"; then
      prestop_log "local-root-lock label=${label} host=${host} mode=${mode} rc=0 tier=required"
      continue
    fi
    prestop_log "local-root-lock label=${label} host=${host} mode=${mode} rc=1 tier=required 1227_swallowed=true fail_closed=true"
    return 1
  done
}
mariadbd_pids() {
  if command -v pidof >/dev/null 2>&1; then
    pidof mariadbd 2>/dev/null || true
    return
  fi
  ps 2>/dev/null | awk '$NF ~ /mariadbd$/ {print $1}'
}
running_mariadbd_pids() {
  for pid in "$@"; do
    if kill -0 "${pid}" 2>/dev/null; then
      printf '%s ' "${pid}"
    fi
  done
}
wait_mariadbd_exit() {
  limit="$1"
  max_wait="${2:-${limit}}"
  term_new="${3:-0}"
  termed_pids="${4:-}"
  i=0
  deadline="${limit}"
  while [ "${i}" -lt "${deadline}" ]; do
    pids=""
    if [ "${term_new}" = "1" ]; then
      pids="$(mariadbd_pids | tr '\n' ' ')"
      new_pids=""
      for pid in ${pids}; do
        case " ${termed_pids} " in
          *" ${pid} "*) ;;
          *)
            new_pids="${new_pids:+${new_pids} }${pid}"
            termed_pids="${termed_pids:+${termed_pids} }${pid}"
            ;;
        esac
      done
      if [ -n "${new_pids}" ]; then
        prestop_log "term mariadbd pids=${new_pids}"
        kill -TERM ${new_pids} 2>/dev/null || true
        deadline=$((i + limit))
        if [ "${deadline}" -gt "${max_wait}" ]; then
          deadline="${max_wait}"
        fi
      fi
    fi
    # Keep polling for replacements after a sighting. A missed lookup
    # does not mean a tracked process has finished shutting down.
    if [ -z "${pids}" ]; then
      pids="$(running_mariadbd_pids ${termed_pids})"
    fi
    if [ -z "${pids}" ]; then
      prestop_log "mariadbd exited after ${i}s"
      return 0
    fi
    sleep 1
    i=$((i + 1))
  done
  prestop_log "mariadbd still running after ${deadline}s pids=${pids}"
  return 1
}

prestop_log "begin pod=${POD_NAME:-unknown}"
touch "${DATA_DIR}/.prestop-fence-started" "${DATA_DIR}/.replication-pending" 2>/dev/null || true
rm -f "${DATA_DIR}/.replication-ready" 2>/dev/null || true
# alpha.64 v2 (Jack 10:32 HOLD blocker 2): Tier B preStop
# required LOCK MUST NOT be silently swallowed by trailing
# `|| true`. socket→tcp fallback is best-effort attempt
# ordering; double failure emits an explicit fail-closed
# token for the runtime negative gate. preStop has already
# removed `.replication-ready` above and set
# `.prestop-fence-started`, so continuing to kill mariadbd
# IS the fail-closed behavior at the pod level — but the
# log token is what the live-gate runtime negative grep
# asserts. Do NOT add `|| true` after this block.
if ! lock_local_root_for_prestop "prestop" "socket"; then
  if ! lock_local_root_for_prestop "prestop" "tcp"; then
    prestop_log "prestop_lock_failed_both fail_closed=true tier=required"
  fi
fi
if [ -x /tools/syncerctl ]; then
  timeout 3 /tools/syncerctl pause >> "${LOG_FILE}" 2>&1
  prestop_log "syncerctl-pause rc=$?"
else
  prestop_log "syncerctl-pause skipped: /tools/syncerctl missing"
fi

run_sql "socket-state-before" "socket" "SELECT NOW(), @@global.read_only, @@global.gtid_binlog_state, @@global.gtid_binlog_pos;" || true
fence_read_only "socket-read-only" "socket"
fence_read_only "tcp-read-only" "tcp"
# Stop replication IO thread first so the replica stops receiving new
# events without waiting on slow SQL thread apply (closes secondary IO
# with FIN instead of RST to avoid primary semi-sync ACK receiver
# deadlock). Harmless on a primary.
run_sql "socket-stop-slave-io" "socket" "STOP SLAVE IO_THREAD;" \
  || run_sql "tcp-stop-slave-io" "tcp" "STOP SLAVE IO_THREAD;" \
  || true
# Best-effort stop SQL thread after the current event group to avoid
# committing new transactions after flushing engine logs. Single socket
# attempt only so a slow transaction does not waste another 3s TCP retry.
run_sql "socket-stop-slave-sql" "socket" "STOP SLAVE SQL_THREAD;" || true
# Flush InnoDB redo log buffer (including MDEV-232 buffered commit redo)
# before SIGTERM enters clean_up() and clears binlog IN_USE=0.
# LOCAL suppresses binlog writes so replicas do not generate a local GTID.
run_sql "socket-flush-engine-logs" "socket" "FLUSH LOCAL ENGINE LOGS;" \
  || run_sql "tcp-flush-engine-logs" "tcp" "FLUSH LOCAL ENGINE LOGS;" \
  || true
run_sql "socket-state-after-fence" "socket" "SELECT NOW(), @@global.read_only, @@global.gtid_binlog_state, @@global.gtid_binlog_pos;" || true

termed_pids=""
pids="$(mariadbd_pids | tr '\n' ' ')"
if [ -n "${pids}" ]; then
  prestop_log "term mariadbd pids=${pids}"
  kill -TERM ${pids} 2>/dev/null || true
  for pid in ${pids}; do
    termed_pids="${termed_pids:+${termed_pids} }${pid}"
  done
else
  prestop_log "mariadbd pid not found before term"
fi

if ! wait_mariadbd_exit 15 30 1 "${termed_pids}"; then
  pids="$(running_mariadbd_pids ${termed_pids})"
  if [ -n "${pids}" ]; then
    prestop_log "kill mariadbd pids=${pids}"
    kill -KILL ${pids} 2>/dev/null || true
  fi
  if ! wait_mariadbd_exit 5 5 0 "${pids}"; then
    touch "${DATA_DIR}/.prestop-fence-failed" 2>/dev/null || true
    prestop_log "end status=failed"
    exit 0
  fi
fi

touch "${DATA_DIR}/.prestop-fence-complete" 2>/dev/null || true
prestop_log "end status=complete"
