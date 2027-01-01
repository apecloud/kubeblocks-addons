#!/bin/sh
set -eu
name="${1:?missing param name}"
value="${2:?missing value}"
name="${name#--}"
url="http://127.0.0.1:${HTTP_PORT:?HTTP_PORT is not set}/flags"
body="{\"${name}\":\"${value}\"}"

if command -v curl >/dev/null 2>&1; then
  res=$(curl -sS -m 10 -X PUT -H 'Content-Type: application/json' -d "${body}" "${url}")
elif command -v python3 >/dev/null 2>&1; then
  res=$(python3 -c '
import sys, urllib.error, urllib.request
req = urllib.request.Request(sys.argv[1], data=sys.argv[2].encode(), method="PUT", headers={"Content-Type": "application/json"})
try:
    print(urllib.request.urlopen(req, timeout=10).read().decode())
except urllib.error.HTTPError as e:
    print(e.read().decode())
' "${url}" "${body}")
else
  echo "neither curl nor python3 is available to update ${name}" >&2
  exit 127
fi

printf '%s\n' "${res}"
if [ "$(printf '%s' "${res}" | tr -d '[:space:]')" != '{"errCode":0}' ]; then
  echo "failed to update ${name}=${value}: ${res}" >&2
  exit 1
fi
