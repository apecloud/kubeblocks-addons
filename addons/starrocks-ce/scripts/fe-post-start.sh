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

# Hook stderr goes to the event. Only PID 1 stdout survives in logs --previous.
emit_fe_timeout_log() {
  export PATH=/usr/bin:/bin LC_ALL=C
  set -o pipefail
  local file=${FE_LOG_FILE:-/opt/starrocks/fe/log/fe.log} raw clean context
  if [[ ! -f $file || ! -r $file || ! -s $file ]]; then
    file="${file%/*}/fe.out"
  fi
  context="budget=${budget}s phase=$phase file=${file##*/}"
  if [[ ! -f $file || ! -r $file || ! -s $file ]]; then
    echo "[fe-post-start] diagnostic log unavailable or empty $context"
    return
  fi

  # Inspect the preceding byte. A partial line may have lost its password key.
  # Preserve trailing newlines while counting bytes in command substitution.
  raw=$(tail -c 16385 "$file" && printf .) || return 1
  raw=${raw%.}
  if (( ${#raw} > 16384 )); then
    if [[ $raw != *$'\n'?* ]]; then
      echo "[fe-post-start] diagnostic log truncated $context"
      return
    fi
    raw=${raw#*$'\n'}
  fi

  # Use literal searches for both environment values, never regexes or argv.
  clean=$(printf '%s' "$raw" | tail -n 200 | awk '
    function hide(s, key,    pos, out) {
      while (length(key) && (pos = index(s, key))) {
        out = out substr(s, 1, pos-1) "<redacted>"
        s = substr(s, pos+length(key))
      }
      return out s
    }
    {
      rest = hide(hide($0, ENVIRON["STARROCKS_PASSWORD"]), ENVIRON["MYSQL_PWD"])
      out = ""
      while (match(tolower(rest), /:\/\/[^\/:[:space:]]+:[^[:space:]]+@|(password[[:space:]]*=[[:space:]]*)?password[[:space:]]*\(|identified[[:space:]]+by[[:space:]]+|(password|passwd|secret|token)["\047]?[[:space:]]*[:=][[:space:]]*/)) {
        prefix = substr(rest, 1, RSTART+RLENGTH-1)
        rest = substr(rest, RSTART+RLENGTH)
        if (prefix ~ /@$/) {
          # Keep the URI scheme and username through the first colon after ://.
          prefix = substr(prefix, 1, RSTART+2+index(substr(prefix, RSTART+3), ":"))
          out = out prefix "<redacted>@"
        } else if (tolower(prefix) ~ /using password: $/ && tolower(rest) ~ /^(yes|no)\)/) {
          out = out prefix
        } else {
          out = out prefix "<redacted>"
          # Keep trailing context only when the value has a clear end.
          if (match(rest, /^(\047([^\047\\]|\\.|\047\047)*\047|"([^"\\]|\\.|"")*"|[^\047"[:space:]][^[:space:]]*)/))
            rest = substr(rest, RLENGTH+1)
          else
            rest = ""
        }
      }
      print out rest
    }
  ') || return 1

  printf '[fe-post-start] begin %s\n%.16384s\n[fe-post-start] end %s\n' "$context" "$clean" "$context"
}

echo "FE postStart timed out after ${budget}s (phase=$phase)" >&2
# Bound both open and write if the runtime stops draining PID 1 stdout.
emit_fe_timeout_log 2>/dev/null >> "${FE_LOG_TARGET:-/proc/1/fd/1}" &
diag_pid=$!
for _ in {1..5}; do
  kill -0 "$diag_pid" 2>/dev/null || exit 1
  sleep 0.1
done
kill -KILL "$diag_pid" 2>/dev/null
wait "$diag_pid" 2>/dev/null
exit 1
