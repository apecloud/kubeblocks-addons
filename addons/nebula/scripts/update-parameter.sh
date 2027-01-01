#!/bin/sh
set -eu
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "Nebula flag update requires key and value; online removal is unsupported" >&2
  exit 1
fi
name="${1:?missing param name}"
value=$2
name="${name#--}"
case "$name" in ''|*[!A-Za-z0-9_]*) echo "invalid flag name" >&2; exit 1 ;; esac
# Keep a string value inside one JSON field. Control bytes are not valid
# in a literal JSON string and are not used by the exposed flags.
if [ "$(printf '%s' "$value" | tr -d '\000-\037')" != "$value" ]; then
  echo "invalid flag value" >&2
  exit 1
fi
value=$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g')
url="http://127.0.0.1:${HTTP_PORT:?HTTP_PORT is not set}/flags"
body="{\"${name}\":\"${value}\"}"

if command -v curl >/dev/null 2>&1; then
  res=$(curl -fsS -m 10 -X PUT -H 'Content-Type: application/json' -d "${body}" "${url}")
elif command -v python3 >/dev/null 2>&1; then
  res=$(python3 -c '
import sys, urllib.error, urllib.request
req = urllib.request.Request(sys.argv[1], data=sys.argv[2].encode(), method="PUT", headers={"Content-Type": "application/json"})
try:
    print(urllib.request.urlopen(req, timeout=10).read().decode())
except urllib.error.HTTPError as e:
    sys.exit("failed to update flag: HTTP %s" % e.code)
' "${url}" "${body}")
else
  echo "neither curl nor python3 is available to update ${name}" >&2
  exit 127
fi

if [ "$(printf '%s' "${res}" | tr -d '[:space:]')" != '{"errCode":0}' ]; then
  echo "failed to update ${name}" >&2
  exit 1
fi
