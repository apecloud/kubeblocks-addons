#!/bin/sh
set -eu

if [ -x "/kb_reload_tools/obtools" ]; then
  OB_CLI="/kb_reload_tools/obtools"
else
  OB_CLI="/kb_tools/obtools"
fi

if [ "$#" -ne 1 ] && [ "$#" -ne 2 ]; then
  printf 'Usage: %s key [value]\n' "$0" >&2
  exit 1
fi

case "$1" in
  ""|"_"|KB_*|*[!abcdefghijklmnopqrstuvwxyz0123456789_]*)
    printf 'invalid oceanbase parameter name: %s\n' "$1" >&2
    exit 1
    ;;
esac

paramName="${1:?missing config}"
if [ "$#" -eq 1 ]; then
  printf '%s 不支持删除\n' "$paramName" >&2
  exit 1
fi
paramValue="${2}"

# obtools adds the outer quotes for observer parameters.
# Keep trailing newlines through command substitution.
escaped=$(printf '%sX' "$paramValue" | sed -e 's/\\/\\\\/g' -e "s/'/''/g")

#The effective scope of the parameter modification. Valid values:
#  * MEMORY: specifies to modify only parameters in the memory, and the modification takes effect immediately. The modification becomes invalid after the server is restarted. However, no parameter supports this mode.
#  * SPFILE: specifies to modify only parameters in the configuration table. The modification takes effect after the server is restarted.
#  * BOTH: specifies to modify parameters in both the configuration table and the memory. The modification takes effect immediately and remains effective after the server is restarted.
set -- --host 127.0.0.1 -uroot -P "${OB_SERVICE_PORT}" param-update --set "${paramName}=${escaped%X}" --scope BOTH
if [ -n "${OB_ROOT_PASSWD:-}" ]; then
  set -- "$@" -p "${OB_ROOT_PASSWD}"
fi
"$OB_CLI" "$@"
