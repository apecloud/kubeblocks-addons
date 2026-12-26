#!/bin/bash

function mysql_exec() {
    local query="$1"
    mysql --user="${MYSQL_ADMIN_USER}" --password="${MYSQL_ADMIN_PASSWORD}" --host=127.0.0.1 -P 3306 -NBe "${query}"
}

paramName="${1:?missing param name}"
paramValue="${2?missing value}"

paramName=${paramName//-/_}
is_loose=false
if [[ ${paramName} == loose_* ]]; then
    is_loose=true
    paramName=${paramName#loose_}
fi
if [[ ! ${paramName} =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    printf '%s\n' "Invalid parameter name: $1" >&2
    exit 1
fi

if [[ ${paramValue} =~ ^-?([0-9]+(\.[0-9]+)?|\.[0-9]+)$ ]]; then
    sql_value=${paramValue}
elif [[ ${paramValue} =~ ^([0-9]+)(K|KB|k|kb)$ ]]; then
    sql_value=$((10#${BASH_REMATCH[1]} * 1024))
elif [[ ${paramValue} =~ ^([0-9]+)(M|MB|m|mb)$ ]]; then
    sql_value=$((10#${BASH_REMATCH[1]} * 1024 * 1024))
elif [[ ${paramValue} =~ ^([0-9]+)(G|GB|g|gb)$ ]]; then
    sql_value=$((10#${BASH_REMATCH[1]} * 1024 * 1024 * 1024))
else
    escaped_value=${paramValue//\\/\\\\}
    escaped_value=${escaped_value//\'/\'\'}
    sql_value="'${escaped_value}'"
fi

if ret=$(mysql_exec "SET GLOBAL ${paramName} = ${sql_value};" 2>&1); then
    printf '%s\n' "Set parameter ${paramName} to value ${paramValue}, result: ${ret}"
    exit 0
fi

# The mysql client may print a password warning before the actual error.
error_line=$(grep -m 1 '^ERROR ' <<< "${ret}" || true)
if [[ ${error_line} == 'ERROR 1045 '* ]]; then
    printf '%s\n' "Failed to set parameter ${paramName} to value ${paramValue}, result: ${ret}" >&2
    exit 1
fi
if [[ ${is_loose} == true && ${error_line} == 'ERROR 1193 '* ]]; then
    printf '%s\n' "Optional parameter ${paramName} is unknown on this instance; skipped."
    exit 0
fi

# Until KubeBlocks #10578 is resolved, keep the action successful and log
# the failure on stdout, the stream kbagent captures on exit 0.
printf '%s\n' "WARNING: failed to set parameter ${paramName} to value ${paramValue} online, result: ${ret}"
exit 0
