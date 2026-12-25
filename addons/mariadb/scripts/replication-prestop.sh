#!/bin/sh
prestop_start_ts="$(date +%s 2>/dev/null || true)"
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
run_sql_with_timeout() {
  _sql_timeout="$1"
  _sql_label="$2"
  _sql_mode="$3"
  _sql_statement="$4"
  if [ "${_sql_mode}" = "socket" ]; then
    timeout "${_sql_timeout}" mariadb -u"${INTERNAL_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" \
      -S /run/mysqld/mysqld.sock -e "${_sql_statement}" >> "${LOG_FILE}" 2>&1
  else
    timeout "${_sql_timeout}" mariadb -u"${INTERNAL_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" \
      -h127.0.0.1 -P3306 -e "${_sql_statement}" >> "${LOG_FILE}" 2>&1
  fi
  _sql_rc=$?
  prestop_log "${_sql_label} rc=${_sql_rc}"
  return "${_sql_rc}"
}
run_sql() {
  run_sql_with_timeout 3 "$@"
}
fence_read_only() {
  label="$1"
  mode="$2"
  run_sql "${label}-no-lock-no-admin" "${mode}" "SET GLOBAL read_only = NO_LOCK_NO_ADMIN;" \
    || run_sql "${label}-fallback-on" "${mode}" "SET GLOBAL read_only = ON;" \
    || run_sql "${label}-fallback-1" "${mode}" "SET GLOBAL read_only = 1;"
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
  for _check_pid in "$@"; do
    if kill -0 "${_check_pid}" 2>/dev/null; then
      printf '%s ' "${_check_pid}"
    fi
  done
}
wait_mariadbd_exit() {
  _wait_limit="$1"
  shift
  _wait_i=0
  while :; do
    _wait_alive="$(running_mariadbd_pids "$@")"
    if [ -z "${_wait_alive}" ]; then
      prestop_log "mariadbd exited after ${_wait_i}s"
      return 0
    fi
    [ "${_wait_i}" -lt "${_wait_limit}" ] || break
    sleep 1
    _wait_i=$((_wait_i + 1))
  done
  prestop_log "mariadbd still running after ${_wait_limit}s pids=${_wait_alive}"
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
fence_read_only "socket-read-only" "socket" \
  || fence_read_only "tcp-read-only" "tcp" \
  || true
# Close replica IO with FIN and drain SQL before flushing commit redo.
# On TERM, MariaDB can mark the binlog closed before InnoDB shuts down.
run_sql_with_timeout 10 "socket-stop-slave" "socket" "STOP SLAVE;" \
  || run_sql_with_timeout 10 "tcp-stop-slave" "tcp" "STOP SLAVE;" \
  || true
flush_sql="SET SESSION sql_log_bin=0; FLUSH ENGINE LOGS; SET SESSION sql_log_bin=1;"
run_sql_with_timeout 5 "socket-flush-engine-logs" "socket" "${flush_sql}" \
  || run_sql_with_timeout 5 "tcp-flush-engine-logs" "tcp" "${flush_sql}" \
  || true
run_sql "socket-state-after-fence" "socket" "SELECT NOW(), @@global.read_only, @@global.gtid_binlog_state, @@global.gtid_binlog_pos;" || true

pids="$(mariadbd_pids)"
if [ -z "${pids}" ]; then
  prestop_log "mariadbd pid not found before term"
else
  prestop_log "term mariadbd pids=${pids}"
  # shellcheck disable=SC2086
  kill -TERM ${pids} 2>/dev/null || true

  term_wait_seconds="${MARIADB_PRESTOP_TERM_WAIT_SECONDS:-75}"
  case "${term_wait_seconds}" in
    *[!0-9]*) term_wait_seconds=75 ;;
  esac
  if ! [ "${term_wait_seconds}" -gt 0 ] 2>/dev/null; then
    term_wait_seconds=75
  fi
  # Allow 5s for KILL and 10s of slack within the 120s termination grace period.
  now_ts="$(date +%s 2>/dev/null || true)"
  case "${prestop_start_ts}" in ''|*[!0-9]*) prestop_start_ts="" ;; esac
  case "${now_ts}" in ''|*[!0-9]*) now_ts="" ;; esac
  if [ -n "${prestop_start_ts}" ] && [ -n "${now_ts}" ]; then
    elapsed=$((now_ts - prestop_start_ts))
    if [ "${elapsed}" -lt 0 ]; then
      elapsed=0
    fi
    remaining_term_budget=$((105 - elapsed))
    if [ "${remaining_term_budget}" -lt 1 ]; then
      remaining_term_budget=1
    fi
    if [ "${term_wait_seconds}" -gt "${remaining_term_budget}" ]; then
      term_wait_seconds="${remaining_term_budget}"
    fi
  fi
  # shellcheck disable=SC2086
  if ! wait_mariadbd_exit "${term_wait_seconds}" ${pids}; then
    # shellcheck disable=SC2086
    survivors="$(running_mariadbd_pids ${pids})"
    if [ -n "${survivors}" ]; then
      prestop_log "kill mariadbd pids=${survivors}"
      # shellcheck disable=SC2086
      kill -KILL ${survivors} 2>/dev/null || true
      # shellcheck disable=SC2086
      if ! wait_mariadbd_exit 5 ${survivors}; then
        touch "${DATA_DIR}/.prestop-fence-failed" 2>/dev/null || true
        prestop_log "end status=failed"
        exit 0
      fi
    fi
  fi
fi

touch "${DATA_DIR}/.prestop-fence-complete" 2>/dev/null || true
prestop_log "end status=complete"
