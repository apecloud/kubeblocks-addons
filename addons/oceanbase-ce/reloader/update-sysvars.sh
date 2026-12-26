#!/bin/sh
set -eu
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "obtools requires key and value; online removal is unsupported" >&2
  exit 1
fi

OB_CLI="/kb_tools/obtools"
paramName="${1:?missing config}"
paramValue="$2"

case "$paramName" in
  ""|"_"|KB_*|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*)
    echo "invalid oceanbase sysvar name: $paramName" >&2
    exit 1
    ;;
esac

# Quote strings as SQL literals. Never retry rejected text as raw SQL.
escaped=$(printf '%sX' "$paramValue" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")
set -- --host 127.0.0.1 -uroot -P "$OB_SERVICE_PORT" var-update --set "$paramName='${escaped%X}'"
if [ -n "${OB_ROOT_PASSWD:-}" ]; then
  set -- "$@" -p "$OB_ROOT_PASSWD"
fi
"$OB_CLI" "$@"
