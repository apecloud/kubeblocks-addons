#!/bin/bash
# export wal-g environments
if [ ! -z "${MYSQL_ADMIN_PASSWORD}" ]; then
  DP_DB_PASSWORD=${MYSQL_ADMIN_PASSWORD}
  DP_DB_USER=${MYSQL_ADMIN_USER}
fi
export WALG_MYSQL_DATASOURCE_NAME="${DP_DB_USER}:${DP_DB_PASSWORD}@tcp(${DP_DB_HOST}:${DP_DB_PORT})/mysql"
export WALG_COMPRESSION_METHOD=zstd
# use datasafed and default config
export WALG_DATASAFED_CONFIG=""
export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export WALG_MYSQL_CHECK_GTIDS=true
export MYSQL_PWD=${DP_DB_PASSWORD}
# work directory to save necessary file for backup
export KB_BACKUP_WORKDIR=${VOLUME_DATA_DIR}/kb-backup

# get binlog basename
MYSQL_CMD_WITH_COL=(mysql "--user=$DP_DB_USER" "--host=$DP_DB_HOST" "--port=$DP_DB_PORT")
MYSQL_CMD=("${MYSQL_CMD_WITH_COL[@]}" --skip-column-names)
log_bin_basename=$("${MYSQL_CMD[@]}" --execute="SHOW VARIABLES LIKE 'log_bin_basename';" | awk -F'\t' '{print $2}')
if [ -z "${log_bin_basename}" ]; then
   echo "ERROR: pod/${DP_TARGET_POD_NAME} connect failed."
   exit 1
fi
LOG_DIR=$(dirname "$log_bin_basename")
LOG_PREFIX=$(basename "$log_bin_basename")

global_latest_bin_log=""
global_last_flush_logs_time=$(date +%s)
global_last_purge_time=$(date +%s)
global_old_size=0
global_flush_bin_logs_interval=600

if [[ ${DP_ARCHIVE_INTERVAL} =~ ^[0-9]+s$ ]];then
  global_flush_bin_logs_interval=${DP_ARCHIVE_INTERVAL%s}
fi

global_backup_in_secondary=
if [ "${TARGET_POD_ROLE}" == "primary" ]; then
   global_backup_in_secondary=f
elif [ "${TARGET_POD_ROLE}" == "secondary" ]; then
   global_backup_in_secondary=t
fi

# checks if the mysql process is ok
function check_mysql_process() {
    is_ok=false
    sql="show slave status\G"
    slave_note="Slave_IO_Running: Yes"
    if [ "${USE_REPLICA_STATUS}" == "true" ]; then
       sql="show replica status\G"
       slave_note="Replica_IO_Running: Yes"
    fi
    for ((i=1;i<4;i++));do
      is_secondary=$("${MYSQL_CMD_WITH_COL[@]}" --execute="${sql}" 2>/dev/null | grep "${slave_note}" &>/dev/null && echo "t" || echo "f")
      if [[ $? -eq 0  && (-z ${TARGET_POD_ROLE} || "${global_backup_in_secondary}" == "${is_secondary}") ]]; then
        is_ok=true
        break
      fi
      DP_error_log "target backup pod/${DP_TARGET_POD_NAME} is not OK, target role: ${TARGET_POD_ROLE}, is_secondary: ${is_secondary}, retry detection!"
      sleep 1
    done
    if [[ ${is_ok} == "false" ]];then
      DP_error_log "target backup pod/${DP_TARGET_POD_NAME} is not OK, target role: ${TARGET_POD_ROLE}, is_secondary: ${is_secondary}"
      exit 1
    fi
}

# clean up expired logfiles, interval is 60s
function purge_expired_files() {
  export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
  local currentUnix=$(date +%s)
  info=$(DP_purge_expired_files "${currentUnix}" "${global_last_purge_time}")
  if [ ! -z "${info}" ]; then
    global_last_purge_time=${currentUnix}
    DP_log "cleanup expired binlog files: ${info}"
    local TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
    DP_save_backup_status_info "${TOTAL_SIZE}"
  fi
}

# flush bin logs, interval is 600s by default
function flush_binlogs() {
  local binlog=$(ls -Ft ${LOG_DIR}/|grep -e "^${LOG_PREFIX}.*[[:digit:]]$" |head -n 1)
  if [ -z ${binlog} ]; then
     return
  fi
  local curr_time=$(date +%s)
  # if size greater than FLUSH_BINLOG_AFTER_SIZE, will flush binary logs.
  if [ $(stat -c%s ${LOG_DIR}/${binlog}) -gt "${FLUSH_BINLOG_AFTER_SIZE}" ]; then
     DP_log "flush binary logs"
     "${MYSQL_CMD[@]}" --execute="flush binary logs"
     global_last_flush_logs_time=${curr_time}
     return
  fi
  local diff_time=$((${curr_time}-${global_last_flush_logs_time}))
  if [[ ${diff_time} -lt ${global_flush_bin_logs_interval} ]]; then
     return
  fi
  local LATEST_TRANS=$(mysqlbinlog "${LOG_DIR}/${binlog}" |grep 'Xid =' |head -n 1)
  # only flush bin logs when Xid exists
  if [[ -n "${LATEST_TRANS}" ]]; then
    DP_log "flush binary logs"
    "${MYSQL_CMD[@]}" --execute="flush binary logs"
  fi
  global_last_flush_logs_time=${curr_time}
}

# upload bin logs by walg
function upload_bin_logs() {
    export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
    global_latest_bin_log=$(ls -Ftr "${LOG_DIR}"/|grep -e "^${LOG_PREFIX}.*[[:digit:]]$"|tail -n 1)
    if [ ! -z "${global_latest_bin_log}" ];then
       global_latest_bin_log="${LOG_DIR}/${global_latest_bin_log}"
    fi
    wal-g binlog-push;
}

# get binlog start time
function get_binlog_start_time() {
  local binlog="${1:?missing binlog name}"
  local time=$(mysqlbinlog "${binlog}" | grep -m 1 "end_log_pos" | awk '{print $1, $2}'|tr -d '#')
  local time=$(date -d "$time" -u '+%Y-%m-%dT%H:%M:%SZ')
  echo $time
}

# pull binlog and decompress
function pull_binlog() {
    file="${1:?missing file name}"
    fileName=$(basename "${file}")
    datasafed pull "${file}" "${fileName}"
    zstd -d --rm "${fileName}"
}

# get the start time for backup.status.timeRange
function get_start_time_for_range() {
   local oldest_bin_log=$(datasafed list -f --recursive / -o json | jq -s -r '.[] | sort_by(.mtime) | .[] | .path' | grep .zst | head -n 1)
   if [ ! -z ${oldest_bin_log} ]; then
     START_TIME=$(DP_analyze_start_time_from_datasafed "${oldest_bin_log}" get_binlog_start_time pull_binlog)
     echo ${START_TIME}
   fi
}

# save backup status info to sync file
function save_backup_status() {
  export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
  local TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
  # if no size changes, return
  if [[ ${TOTAL_SIZE} == ${global_old_size} ]];then
     return
  fi
  global_old_size=${TOTAL_SIZE}
  local START_TIME=$(get_start_time_for_range)
  local STOP_TIME=$(get_binlog_start_time ${global_latest_bin_log})
  DP_save_backup_status_info "${TOTAL_SIZE}" "${START_TIME}" "${STOP_TIME}"
}

# getent ahosts emits a row per socket type for each address.
resolve_ips() (
  set -o pipefail
  getent ahosts "$1." |
    awk '$2 == "STREAM" { print $1; found=1 } END { if (!found) exit 1 }' |
    LC_ALL=C sort -u
)

roster_matches_dns() {
  local headless=${1#*.} host expected published
  expected=$(
    for host in "$@"; do
      [[ ${host#*.} == "$headless" ]] || return 1
      resolve_ips "$host" || return 1
    done
  ) || return 1
  # Keep duplicates across Pods so two names sharing an IP cannot count as two members.
  expected=$(LC_ALL=C sort <<< "$expected") || return 1
  published=$(resolve_ips "$headless") || return 1
  [[ $expected == "$published" ]]
}

# List the primary logs that precede every replica's applied source file.
get_synced_binlogs() {
  local roster=${MYSQL_PITR_POD_FQDNS:-} host pod status_output current_file binlog
  local index=0 min_index=$#
  local -A binlog_index=() member_hosts=()
  local -a replica_cmd members
  [[ -n $DP_TARGET_POD_NAME && -n $roster && $roster != *, && $roster != *$'\n'* ]] || return 1
  IFS=, read -r -a members <<< "$roster"
  for host in "${members[@]}"; do
    # KubeBlocks prefixes each member FQDN with the Pod name.
    pod=${host%%.*}
    [[ -n $pod && $host == "$pod".?* && -z ${member_hosts[$pod]+found} ]] || return 1
    member_hosts["$pod"]=$host
  done
  [[ -n ${member_hosts[$DP_TARGET_POD_NAME]+found} ]] || return 1
  unset 'member_hosts[$DP_TARGET_POD_NAME]'
  (( ${#member_hosts[@]} > 0 )) || return 1

  for binlog in "$@"; do
    binlog_index["$binlog"]=$index
    index=$((index + 1))
  done
  for host in "${member_hosts[@]}"; do
    # Vertical output needs column names to distinguish applied and read-ahead positions.
    replica_cmd=(mysql "--user=$DP_DB_USER" "--host=$host" "--port=$DP_DB_PORT" --column-names)
    if ! status_output=$("${replica_cmd[@]}" --execute='SHOW REPLICA STATUS\G' 2>/dev/null) &&
       ! status_output=$("${replica_cmd[@]}" --execute='SHOW SLAVE STATUS\G'); then
      return 1
    fi
    current_file=$(awk '
      /^[[:space:]]*(Replica|Slave)_IO_Running: Yes$/ { connected++ }
      match($0, /^[[:space:]]*Relay_(Source|Master)_Log_File: /) { file = substr($0, RLENGTH+1); count++ }
      END { if (connected != 1 || count != 1 || file == "") exit 1; print file }
    ' <<< "$status_output") || return 1
    # Exact membership also verifies the live prefix and numeric suffix.
    [[ -n ${binlog_index[$current_file]+found} ]] || return 1
    index=${binlog_index[$current_file]}
    if (( index < min_index )); then min_index=$index; fi
  done
  # The backup Pod's environment predates any scale-out. Recheck it before purging.
  roster_matches_dns "${members[@]}" || return 1
  printf '%s\n' "${@:1:min_index}"
}

get_uploaded_binlogs() {
  export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
  # WAL-G binlog-replay lists the direct objects in this folder.
  local archive_dir=binlog_005/ listing
  listing=$(datasafed list -f "/$archive_dir" -o json) || return 1
  jq -r --arg dir "$archive_dir" --arg prefix "$LOG_PREFIX." '
    .[].path | ltrimstr("/") | select(startswith($dir)) | ltrimstr($dir)
    | select(startswith($prefix) and (ltrimstr($prefix) | test("^[0-9]+\\.zst\\z")))
    | rtrimstr(".zst")
  ' <<< "$listing" || return 1
}

purge_master_binlogs() {
  local inventory row binlog synced_binlogs
  local -a binlogs=()
  if ! inventory=$("${MYSQL_CMD[@]}" --execute='SHOW BINARY LOGS') || [[ -z $inventory ]]; then
    echo "Cannot read the primary binlog inventory, skipping cleanup"
    return 0
  fi
  # A PURGE target is a SQL string literal. Skip names that require mode-dependent escaping.
  if [[ $LOG_PREFIX == *"'"* || $LOG_PREFIX == *'\'* || $LOG_PREFIX == *[[:cntrl:]]* ]]; then
    echo "Cannot safely quote the binlog prefix, skipping cleanup"
    return 0
  fi
  while IFS= read -r row; do
    binlog=${row%%$'\t'*}
    if [[ $binlog == "$row" || $binlog != "$LOG_PREFIX."* || ! ${binlog#"$LOG_PREFIX."} =~ ^[0-9]+$ ]]; then
      echo "Unexpected primary binlog inventory, skipping cleanup"
      return 0
    fi
    binlogs+=("$binlog")
  done <<< "$inventory"
  local keep_tail_start=$((${#binlogs[@]} - 5))
  (( keep_tail_start > 0 )) || return 0

  if ! synced_binlogs=$(get_synced_binlogs "${binlogs[@]}") || [[ -z $synced_binlogs ]]; then
    echo "No confirmed synced binlog prefix, skipping cleanup"
    return 0
  fi
  local -A uploaded=()
  while IFS= read -r binlog; do
    uploaded["$binlog"]=1
  done <<< "$1"

  # PURGE TO removes everything before its argument. Stop at the first gap.
  local first_kept=0
  while IFS= read -r binlog; do
    (( first_kept < keep_tail_start )) || break
    [[ ${binlogs[first_kept]} == "$binlog" && -n ${uploaded[$binlog]} ]] || break
    first_kept=$((first_kept + 1))
  done <<< "$synced_binlogs"
  (( first_kept > 0 )) || return 0

  binlog=${binlogs[first_kept]}
  if "${MYSQL_CMD[@]}" --execute="PURGE BINARY LOGS TO '$binlog'"; then
    echo "Purged primary binlogs before $binlog"
  else
    echo "Failed to purge primary binlogs before $binlog"
  fi
}

cleanup_mysql_binlogs() {
  local uploaded_binlogs
  if ! uploaded_binlogs=$(get_uploaded_binlogs) || [[ -z $uploaded_binlogs ]]; then
    echo "No confirmed uploaded binlogs, skipping cleanup"
    return 0
  fi
  # The archive policy uploads only the primary's binlogs.
  purge_master_binlogs "$uploaded_binlogs"
}

# trap term signal
trap "echo 'Terminating...' && sync && exit 0" TERM
DP_log "start to archive binlog"
if [ -f "${VOLUME_DATA_DIR}/binlog.000004" ]; then
   # will create a binlog.000004 after hscale by xtrabckup.
   cp ${VOLUME_DATA_DIR}/binlog.000004 ${VOLUME_DATA_DIR}/binlog/binlog.000004
fi
while true; do
  # check if mysql process is ok
  check_mysql_process

  # flush bin logs
  flush_binlogs

  # upload bin log
  upload_bin_logs

  # save backup status which will be updated to `backup` CR by the sidecar
  save_backup_status

  # purge the expired bin logs
  purge_expired_files

  # clean up synced and uploaded binary log files when disk usage >= 80%
  disk_usage=$(df -h ${LOG_DIR} | awk 'NR==2 {print $5}' | cut -d'%' -f1)
  if [ -n "${disk_usage}" ] && [ "${disk_usage}" -ge 80 ] && [ "${PURGE_BINLOG}" = "on" ]; then
      echo "Executing cleanup_mysql_binlogs due to: Disk usage is ${disk_usage}% (>= 80%)"
      cleanup_mysql_binlogs
  fi

  sleep "${BINLOG_ARCHIVE_INTERVAL}"
done
