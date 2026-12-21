#!/bin/sh
proc_net="${MARIADB_STANDALONE_PROC_NET_DIR:-/proc/net}"
if cat "${proc_net}/tcp" "${proc_net}/tcp6" 2>/dev/null |
  awk '$4 == "0A" && $2 ~ /:0CEA$/ { found = 1 } END { exit !found }'; then
  printf '%s' primary
  exit 0
fi
echo "mariadbd is not listening on TCP 3306 yet" >&2
exit 1
