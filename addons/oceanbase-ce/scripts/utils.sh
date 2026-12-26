#!/usr/bin/env bash

OB_OBSERVER_BIN=${OB_OBSERVER_BIN:-}
if [ -z "$OB_OBSERVER_BIN" ]; then
  if [ -x "/home/admin/oceanbase/bin/observer" ]; then
    OB_OBSERVER_BIN="/home/admin/oceanbase/bin/observer"
  elif [ -x "/root/demo/bin/observer" ]; then
    OB_OBSERVER_BIN="/root/demo/bin/observer"
    export LD_LIBRARY_PATH="/root/demo/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  fi
fi
if [ -n "$OB_OBSERVER_BIN" ]; then
  echo "OB_OBSERVER_BIN: $OB_OBSERVER_BIN"
fi

OB_PROC_ROOT="${OB_PROC_ROOT:-/proc}"
OB_PID_CAPTURE_TIMEOUT_SEC="${OB_PID_CAPTURE_TIMEOUT_SEC:-5}"
OB_SUPERVISE_INTERVAL_SEC="${OB_SUPERVISE_INTERVAL_SEC:-2}"
OB_TCP_PROBE_TIMEOUT_SEC="${OB_TCP_PROBE_TIMEOUT_SEC:-3}"
OB_READY_FLAG_FILE="${OB_READY_FLAG_FILE:-/tmp/ready}"
OBSERVER_PID="${OBSERVER_PID:-}"
OB_SHUTDOWN_TIMEOUT_SEC="${OB_SHUTDOWN_TIMEOUT_SEC:-125}"
OB_STOPPING="${OB_STOPPING:-0}"
OB_SLEEP_PID="${OB_SLEEP_PID:-}"

function prepare_dirs {
  # log dir
  mkdir -p /home/admin/log/log
  ln -sfn /home/admin/log/log ${OB_HOME_DIR}/log

  mkdir -p  ${OB_HOME_DIR}/store
  # data log dir
  mkdir -p /home/admin/data-log/clog

  ln -sfn /home/admin/data-log/clog ${OB_HOME_DIR}/store/clog
  mkdir -p /home/admin/data-log/ilog
  ln -sfn /home/admin/data-log/ilog ${OB_HOME_DIR}/store/ilog

  mkdir -p /home/admin/data-file/slog
  ln -sfn /home/admin/data-file/slog ${OB_HOME_DIR}/store/slog
  mkdir -p /home/admin/data-file/etc
  ln -sfn /home/admin/data-file/etc ${OB_HOME_DIR}/store/etc
  mkdir -p /home/admin/data-file/sort_dir
  ln -sfn /home/admin/data-file/sort_dir ${OB_HOME_DIR}/store/sort_dir
  mkdir -p /home/admin/data-file/sstable
  ln -sfn /home/admin/data-file/sstable ${OB_HOME_DIR}/store/sstable
  # chown -R root:root ${OB_HOME_DIR}

  # link /home/admin/workdir/admin dir to /home/admin/oceanbase/admin
  ln -sfn /home/admin/oceanbase/admin ${OB_HOME_DIR}/admin
}

function clean_dirs {
  rm -rf ${OB_HOME_DIR}/etc
  rm -rf ${OB_HOME_DIR}/store/*
  rm -rf /home/admin/data-log/*
  rm -rf /home/admin/data-file/*
  rm -rf /home/admin/log/log
}

function is_recovering {
  if [ -f "/home/admin/workdir/etc/observer.config.bin" ]; then
    echo "True"
  else
    echo "False"
  fi
}

function check_if_ip_changed {
  curr_pod_ip=$(get_pod_ip ${POD_NAME})
  if [ -z "$(cat /home/admin/data-file/etc/observer.conf.bin | grep ${curr_pod_ip})" ]; then
    echo "Changed"
  else
    echo "Not Changed"
  fi
}

function create_ready_flag {
  touch "$OB_READY_FLAG_FILE"
}

function remove_ready_flag {
  rm -f "$OB_READY_FLAG_FILE"
}

function is_observer_pid_alive {
  local pid="$1" comm key state
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  if [ ! -d "$OB_PROC_ROOT" ]; then
    if kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
    return 1
  fi

  # The PID may have been reused, or the process may already be a zombie.
  IFS= read -r comm 2>/dev/null < "$OB_PROC_ROOT/$pid/comm"
  [ "$comm" = observer ] || return 1
  while read -r key state _; do
    if [ "$key" = State: ]; then
      if [[ -n "$state" && "$state" != [ZXx]* ]]; then
        return 0
      fi
      return 1
    fi
  done 2>/dev/null < "$OB_PROC_ROOT/$pid/status"
  return 1
}

function capture_observer_pid {
  local pid pidfile="${OB_HOME_DIR:-/home/admin/workdir}/run/observer.pid"
  local retries=$((OB_PID_CAPTURE_TIMEOUT_SEC * 5))
  while true; do
    if [ -r "$pidfile" ]; then
      read -r pid 2>/dev/null < "$pidfile"
      if is_observer_pid_alive "$pid"; then
        OBSERVER_PID="$pid"
        return 0
      fi
    fi
    if command -v pidof >/dev/null 2>&1; then
      for pid in $(pidof observer 2>/dev/null); do
        if is_observer_pid_alive "$pid"; then
          OBSERVER_PID="$pid"
          return 0
        fi
      done
    fi
    (( retries > 0 )) || return 1
    sleep 0.2
    retries=$((retries - 1))
  done
}

function is_observer_alive {
  if [ -n "$OBSERVER_PID" ] && is_observer_pid_alive "$OBSERVER_PID"; then
    return 0
  fi
  # Rescan once, retaining the previous PID on failure to keep DNS waits supervised.
  OB_PID_CAPTURE_TIMEOUT_SEC=0 capture_observer_pid
}

function abort_observer_startup {
  local stage="${1:-unknown}"
  remove_ready_flag
  echo "ERROR: observer exited or failed during stage [${stage}]; check /home/admin/workdir/log/observer.log.wf for details" >&2
  exit 1
}

function ensure_observer_alive {
  is_observer_alive || abort_observer_startup "${1:-supervision}"
}

# Bash can interrupt wait for a trapped signal while a foreground sleep would defer it.
function interruptible_sleep {
  sleep "${1:-1}" >/dev/null 2>&1 &
  OB_SLEEP_PID=$!
  wait "$OB_SLEEP_PID" 2>/dev/null || true
  OB_SLEEP_PID=""
}

function handle_shutdown_signal {
  [ "${OB_STOPPING:-0}" -eq 0 ] || return 0
  OB_STOPPING=1
  trap '' TERM INT

  if [ -n "${OB_SLEEP_PID:-}" ]; then
    kill "$OB_SLEEP_PID" 2>/dev/null || true
    wait "$OB_SLEEP_PID" 2>/dev/null || true
    OB_SLEEP_PID=""
  fi

  remove_ready_flag
  if ! is_observer_alive; then
    echo "INFO: received shutdown signal, no active observer process, exiting"
    exit 0
  fi

  local target_pid="$OBSERVER_PID" timeout_sec="$OB_SHUTDOWN_TIMEOUT_SEC"
  [[ "$timeout_sec" =~ ^[0-9]+$ ]] || timeout_sec=125
  local retries=$((timeout_sec * 5))
  echo "INFO: received shutdown signal, sending SIGUSR1 to observer (pid=${target_pid})"
  kill -s USR1 "$target_pid" 2>/dev/null || true
  while true; do
    if ! is_observer_alive; then
      echo "INFO: observer (pid=${target_pid}) exited gracefully"
      exit 0
    fi
    (( retries > 0 )) || break
    sleep 0.2
    retries=$((retries - 1))
  done

  echo "ERROR: observer (pid=${target_pid}) did not exit within ${timeout_sec}s after SIGUSR1" >&2
  exit 1
}

function sleep_with_supervision {
  local remaining="$1" stage="$2" step="$OB_SUPERVISE_INTERVAL_SEC"
  [[ "$step" =~ ^[1-9][0-9]*$ ]] || step=2
  [[ "$remaining" =~ ^[1-9][0-9]*$ ]] || remaining=$step
  ensure_observer_alive "$stage"
  while (( remaining > 0 )); do
    (( step <= remaining )) || step=$remaining
    interruptible_sleep "$step"
    ensure_observer_alive "$stage"
    remaining=$((remaining - step))
  done
}

function probe_tcp_port {
  local timeout_sec="${3:-$OB_TCP_PROBE_TIMEOUT_SEC}"
  local wrapper=()
  if command -v timeout >/dev/null 2>&1; then
    wrapper=(timeout "$timeout_sec")
  fi
  "${wrapper[@]}" bash -c "echo > \"/dev/tcp/\$1/\$2\"" _ "$1" "$2" >/dev/null 2>&1
}

function wait_for_observer_ready {
  echo "Wait for observer on this node to be ready"
  until ensure_observer_alive "wait_for_observer_ready" && probe_tcp_port 127.0.0.1 "$OB_SERVICE_PORT"; do
    echo "observer on this node is not ready, wait for a moment..."
    sleep_with_supervision 10 "wait_for_observer_ready"
  done
  ensure_observer_alive "wait_for_observer_ready"
}

function wait_for_observer_active {
  curr_pod_ip=$(get_pod_ip "$POD_NAME") || abort_observer_startup "wait_for_observer_active"
  until ensure_observer_alive "wait_for_observer_active" && conn_local_obdb "SELECT * FROM DBA_OB_SERVERS\G"; do
    echo "the server is not ready yet, wait for it..."
    sleep_with_supervision 10 "wait_for_observer_active"
  done

  until ensure_observer_alive "wait_for_observer_active" &&
    [ -n "$(conn_local_obdb "SELECT * FROM DBA_OB_SERVERS WHERE SVR_IP = '${curr_pod_ip}' and STATUS = 'ACTIVE' and START_SERVICE_TIME IS NOT NULL")" ]; do
    echo "Wait for the server to be ready..."
    sleep_with_supervision 10 "wait_for_observer_active"
  done
}

function wait_for_observer_start {
  echo "check if the server has been initialized"
  wait_time=30  # wait up to 30 seconds
  elapsed_time=0
  filename=$OB_HOME_DIR/log/observer.log
  while [ $elapsed_time -lt $wait_time ]; do
    if grep -q 'success to start root service monitor' $filename; then
      echo "oceanbase has been initialized successfully"
      break
    else
      echo "oceanbase is not initialized yet, wait for it..."
      sleep 1
      elapsed_time=$((elapsed_time + 1))
    fi
  done

  if [ $elapsed_time -ge $wait_time ]; then
    echo "Failed to init server exit..."
    exit 1
  fi
}

function get_pod_ip {
  SUBDOMAIN=${OB_COMPONENT_NAME}-headless
  pod_name=${1:?missing pod name}
  if [ "$OB_USE_CLUSTER_IP" = "enabled" ]; then
    # get suffix of pod name
    pod_ordinal=$(echo $pod_name | awk -F '-' '{print $(NF)}')
    # parse service name
    replica_hostname=${OB_COMPONENT_NAME}-ordinal-${pod_ordinal}
  else
    replica_hostname=${pod_name}.${SUBDOMAIN}
  fi
  local remaining interval="$OB_SUPERVISE_INTERVAL_SEC"
  [[ "$interval" =~ ^[1-9][0-9]*$ ]] || interval=2
  while true; do
    if [ -n "$OBSERVER_PID" ]; then
      is_observer_alive || return 1
    fi
    replica_ip=$(getent hosts "$replica_hostname" 2>/dev/null | awk '{print $1}')
    if [ -n "$replica_ip" ]; then
      echo "$replica_ip"
      return 0
    fi
    if [ -z "$OBSERVER_PID" ]; then
      sleep 5
      continue
    fi
    # In a command substitution only the parent should report failure and exit.
    for ((remaining=5; remaining>0; remaining-=interval)); do
      sleep "$((remaining < interval ? remaining : interval))"
      is_observer_alive || return 1
    done
  done
}

function start_observer {
  if [ -z "$OB_OBSERVER_BIN" ] || [ ! -x "$OB_OBSERVER_BIN" ]; then
    echo "FATAL: observer binary not found" >&2; exit 1
  fi
  echo "Start observer process as normal server..."
  # if debug mode is enabled, set log level to debug
  local loglevel="INFO"
  # parse the config file
  default_configs='cpu_count=4,memory_limit=8G,system_memory=1G,__min_full_resource_pool_memory=1073741824,datafile_size=40G,log_disk_size=40G,net_thread_count=2,stack_size=512K,cache_wash_threshold=1G,schema_history_expire_time=1d'

  # check if file exists
  if [ -f "/kb-config/oceanbase.conf" ]; then
    echo "KubeBlocks config found, applying customized configs"
    customized_config=$(awk '
      { gsub(/\r/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
      /^($|#)/ { next }
      {
        sub(/[[:space:]]*=[[:space:]]*/, "=")
        printf "%s%s", sep, $0
        sep = ","
      }
    ' /kb-config/oceanbase.conf)
    echo "customized_config: $customized_config"
    default_configs=${customized_config:-$default_configs}
  fi

  # get IP address of the current pod
  curr_pod_ip=$(get_pod_ip "${POD_NAME}")

  cluster_id=${OB_CLUSTER_ID:-1}

  "$OB_OBSERVER_BIN" --appname "${OB_COMPONENT_NAME}" \
    --cluster_id "${cluster_id}" --zone "$ZONE_NAME" \
    -I "${curr_pod_ip}" \
    --rpc_port "${OB_RPC_PORT}" \
    --mysql_port "${OB_SERVICE_PORT}" \
    -d "${OB_HOME_DIR}/store/" \
    -l "$loglevel" -o "config_additional_dir=${OB_HOME_DIR}/store/etc,${default_configs}"
}

function start_observer_with_exsting_configs {
  if [ -z "$OB_OBSERVER_BIN" ] || [ ! -x "$OB_OBSERVER_BIN" ]; then
    echo "FATAL: observer binary not found" >&2; exit 1
  fi
  echo "Start observer with existing configs"
  # Start observer w/o any flags
  $OB_OBSERVER_BIN
}

function update_root_password {
  echo "update root password"
  conn_local_wo_passwd "ALTER USER 'root'@'%' IDENTIFIED BY '${OB_ROOT_PASSWD}';"
  echo "root password has been updated"
}

function get_ob_major_version {
  version=$($OB_OBSERVER_BIN --version 2>&1  | grep -oP '(\d+\.\d+\.\d+)')
  echo $version
}

function get_ob_full_version {
  version=$($OB_OBSERVER_BIN --version 2>&1  | grep -oP '(\d+\.\d+\.\d+\.\d+)')
  echo $version
}

function version_gt() { test "$(echo "$@" | tr " " "\n" | sort -V | head -n 1)" != "$1"; }
function version_le() { test "$(echo "$@" | tr " " "\n" | sort -V | head -n 1)" == "$1"; }
function version_lt() { test "$(echo "$@" | tr " " "\n" | sort -rV | head -n 1)" != "$1"; }
function version_ge() { test "$(echo "$@" | tr " " "\n" | sort -rV | head -n 1)" == "$1"; }
function version_eq() {
  version_ge $1 $2
  ret1=$?
  version_le $1 $2
  ret2=$?
  return $(($ret1 || $ret2))
}

function adjust_ob_cluster_ip_feat {
  if [ "$OB_USE_CLUSTER_IP" = "enabled" ]; then
  current_version=$(get_ob_full_version)
  major_version=$(get_ob_major_version)
  # >= 4.2.1.4 && != 4.2.2.x
  # if major_version = 4.2.2, set OB_USE_CLUSTER_IP to disabled
  # if major versioni >= 4.2.3, set OB_USE_CLUSTER_IP to enabled
  # if major version = 4.2.1, and full version > 4.2.1.3, set OB_USE_CLUSTER_IP to enabled
  # otherwise, set OB_USE_CLUSTER_IP to disabled
  if version_eq $major_version  "4.2.2"; then
    OB_USE_CLUSTER_IP="disabled"
  elif version_ge $major_version "4.2.3"; then
    OB_USE_CLUSTER_IP="enabled"
  elif version_eq $major_version "4.2.1"; then
    if version_gt $current_version "4.2.1.3"; then
      OB_USE_CLUSTER_IP="enabled"
    else
      OB_USE_CLUSTER_IP="disabled"
    fi
  else
    OB_USE_CLUSTER_IP="disabled"
  fi
fi
echo "OB_USE_CLUSTER_IP: $OB_USE_CLUSTER_IP"
}

function wait_for_observer_to_term {
  while true; do
    sleep_with_supervision "$OB_SUPERVISE_INTERVAL_SEC" "wait_for_observer_to_term"
  done
}