#!/bin/bash

function mysql_exec() {
    local query="$1"
    mysql --user="${MYSQL_ADMIN_USER}" --password="${MYSQL_ADMIN_PASSWORD}" --host=127.0.0.1 -P 3306 -NBe "${query}"
}

paramName="${1:?missing param name}"
paramValue="${2:?missing value}"

paramName=${paramName//-/_}
is_loose=false
if [[ ${paramName} == loose_* ]]; then
    is_loose=true
    paramName=${paramName#loose_}
fi
if [[ ! ${paramName} =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    echo "Invalid parameter name: $1" >&2
    exit 1
fi

var_int=-1
if [[ "${paramValue}" =~ ^[0-9]+$ ]]; then
    var_int="${paramValue}"
fi
if [ "${var_int}" -lt 0 ]; then
    if [[ "${paramValue}" =~ ^([0-9]+)(K|KB|k|kb)$ ]]; then
        number="${BASH_REMATCH[1]}"
        var_int=$((number * 1024))
    elif [[ "${paramValue}" =~ ^([0-9]+)(M|MB|m|mb)$ ]]; then
        number="${BASH_REMATCH[1]}"
        var_int=$((number * 1024 * 1024))
    elif [[ "${paramValue}" =~ ^([0-9]+)(G|GB|g|gb)$ ]]; then
        number="${BASH_REMATCH[1]}"
        var_int=$((number * 1024 * 1024 * 1024))
    fi
fi

if [ "${var_int}" -ge 0 ]; then
    ret=$(mysql_exec "SET GLOBAL ${paramName} = ${var_int};" 2>&1)
    status=$?
else
    escaped_value=${paramValue//\\/\\\\}
    escaped_value=${escaped_value//\'/\'\'}
    ret=$(mysql_exec "SET GLOBAL ${paramName} = '${escaped_value}';" 2>&1)
    status=$?
fi

if [ $status -ne 0 ]; then
    error_line=$(grep -m 1 '^ERROR ' <<< "${ret}")
    if [[ ${error_line} == 'ERROR 1238 '* ]]; then
        echo "Parameter ${paramName} is read-only; a restart is required to apply it."
        exit 0
    fi
    if [[ ${is_loose} == true && ${error_line} == 'ERROR 1193 '* ]]; then
        echo "Optional parameter ${paramName} is unknown on this instance; skipped."
        exit 0
    fi
    echo "Failed to set parameter ${paramName} to value ${paramValue}, result: ${ret}" >&2
    exit 1
else
    echo "Set parameter ${paramName} to value ${paramValue}, result: ${ret}"
fi

