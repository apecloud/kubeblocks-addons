#!/usr/bin/env bash

idx=${POD_NAME##*-}
if [ "$idx" != "0" ]; then
  exit 0
fi

set +x
# postStart completes before startupProbe begins. The hook has its own
# 300-second limit by default. Override it with POST_START_TIMEOUT_SECS.
budget=${POST_START_TIMEOUT_SECS:-300}
command_timeout=${POST_START_MYSQL_COMMAND_TIMEOUT_SECS:-5}
if [[ ! $budget =~ ^[1-9][0-9]*$ || ! $command_timeout =~ ^[1-9][0-9]*$ ]]; then
  echo "FE postStart requires positive integer timeouts" >&2
  exit 1
fi
phase=init
deadline=$((SECONDS + budget))
mysql_args=(--connect-timeout=1 -h127.0.0.1 -uroot -P9030)

stop_mysql() {
  if [[ -n $mysql_pid ]]; then
    kill -KILL "$mysql_pid" 2>/dev/null
    wait "$mysql_pid" 2>/dev/null
    mysql_pid=
  fi
}
mysql_pid=
trap stop_mysql EXIT
trap 'exit 1' TERM INT

run_mysql() {
  local limit=$((SECONDS + command_timeout)) rc
  (( limit > deadline )) && limit=$deadline
  (( SECONDS < limit )) || return 1
  phase=$1

  if [[ $phase == query ]]; then
    # SELECT 1 can fail before a backend is available.
    MYSQL_PWD="${STARROCKS_PASSWORD:-${MYSQL_PWD:-}}" mysql "${mysql_args[@]}" -e "show databases" &
  else
    printf "SET PASSWORD = PASSWORD('%s');\n" "${STARROCKS_PASSWORD:-${MYSQL_PWD:-}}" |
      MYSQL_PWD="" mysql "${mysql_args[@]}" &
  fi
  mysql_pid=$!

  # Bound the query too, even in images without the timeout utility.
  while kill -0 "$mysql_pid" 2>/dev/null; do
    if (( SECONDS >= limit )); then
      stop_mysql
      return 1
    fi
    sleep 0.1
  done
  wait "$mysql_pid"
  rc=$?
  mysql_pid=
  return "$rc"
} >/dev/null 2>&1

while (( SECONDS < deadline )); do
  run_mysql query && exit 0
  run_mysql set-password
  (( SECONDS < deadline )) && sleep 1
done

echo "FE postStart timed out after ${budget}s (phase=$phase)" >&2
exit 1
