#!/bin/sh
set -eu
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "usage: update-parameter.sh NAME VALUE; online parameter removal is not supported" >&2
  exit 1
fi
name="${1#--}"
value="$2"
case "${name}" in
  '' | *[!A-Za-z0-9_]*)
    echo "invalid parameter name" >&2
    exit 1
    ;;
esac
case "${value}" in
  *[[:cntrl:]]*)
    echo "failed to update ${name}: value contains control characters" >&2
    exit 1
    ;;
esac
url="http://127.0.0.1:${HTTP_PORT:?HTTP_PORT is not set}/flags"
body="{\"${name}\":\"$(printf '%s' "${value}" | sed 's/[\\"]/\\&/g')\"}"

if command -v curl >/dev/null 2>&1; then
  res=$(curl -s -m 10 -X PUT -H 'Content-Type: application/json' -w '%{http_code}' -d "${body}" "${url}" 2>/dev/null) || {
    rc=$?
    echo "failed to update ${name}: curl exit code ${rc}" >&2
    exit "${rc}"
  }
elif command -v python3 >/dev/null 2>&1; then
  res=$(python3 -c '
import os, sys, urllib.error, urllib.request
try:
    req = urllib.request.Request(sys.argv[1], data=os.fsencode(sys.argv[2]), method="PUT", headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as rsp:
        print("%s%d" % (rsp.read().decode(), rsp.status))
except urllib.error.HTTPError as e:
    print(e.code)
except Exception as e:
    sys.exit("failed to update %s: %s" % (sys.argv[3], type(e).__name__))
' "${url}" "${body}" "${name}")
else
  echo "neither curl nor python3 is available to update ${name}" >&2
  exit 127
fi

case "$(printf '%s' "${res}" | tr -d '[:space:]')" in
  '{"errCode":0}2'??) ;;
  *)
    echo "failed to update ${name}: request rejected, HTTP ${res#"${res%???}"}" >&2
    exit 1
    ;;
esac
