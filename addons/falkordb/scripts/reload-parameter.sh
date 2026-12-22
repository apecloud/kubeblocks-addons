#!/bin/bash
set -eu
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "FalkorDB CONFIG SET requires key and value; online removal is unsupported" >&2
  exit 1
fi

paramName=${1%% *}
paramValue=$2
if [[ $1 == *" "* ]]; then
  paramValue="${1#* } $2"
fi
if [[ $paramValue == '""' ]]; then
  paramValue=""
fi
# redis-cli may exit zero on a protocol error.
export REDISCLI_AUTH="${REDIS_DEFAULT_PASSWORD:-}"
reply=$(redis-cli ${REDIS_CLI_TLS_CMD:-} -p "${SERVICE_PORT:-6379}" CONFIG SET "$paramName" "$paramValue")
if [[ $reply != OK ]]; then
  echo "FalkorDB CONFIG SET failed" >&2
  exit 1
fi
