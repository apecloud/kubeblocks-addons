#!/bin/bash

# KBAgent publishes stderr. Only explicit, sanitized diagnostics may reach it.
exec 3>&2 2>/dev/null
set -eu
export LC_ALL=C

fail() {
    trap - EXIT
    printf '%s\n' "$2" >&3
    exit "$1"
}

# Unexpected failures cannot confirm a rejection, even if their status is 112.
prefix=""
trap 'fail 1 "${prefix}mysql client failure"' EXIT

mysql_exec() {
    local query="$1"
    mysql --user="${MYSQL_ADMIN_USER}" --password="${MYSQL_ADMIN_PASSWORD}" --host=127.0.0.1 -P 3306 -NBe "${query}" 3>&-
}

if (( $# < 1 || $# > 2 )); then
    fail 1 "Invalid argument count"
fi

paramName=${1//-/_}
is_loose=false
if [[ $paramName == loose_* ]]; then
    is_loose=true
    paramName=${paramName#loose_}
fi
if (( ${#paramName} > 64 )) || [[ $paramName == *$'\n'* || $paramName == *$'\r'* || ! $paramName =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
    fail 112 "Invalid parameter name"
fi
prefix="$paramName: "

# A missing second argument removes the override. Empty and DEFAULT are strings.
paramValue=${2-}
if (( $# == 1 )); then
    shopt -s nocasematch
    case "$paramName" in
        loose_read_only|loose_super_read_only)
            # Strip a mixed-case optional prefix once, just like lowercase loose_.
            if [[ $is_loose == false ]]; then
                paramName=${paramName#*_}
                prefix="$paramName: "
            fi
            ;;
        innodb_buffer_pool_size|innodb_redo_log_capacity)
            # DEFAULT cannot reproduce sizes calculated at startup. Older servers
            # return no row. Keep client warnings out of the two-column batch output.
            if ! sizing=$(mysql_exec "SHOW GLOBAL VARIABLES WHERE Variable_name = 'innodb_dedicated_server';"); then
                fail 1 "${prefix}mysql client failure"
            fi
            sizing_pattern=$'(^|\n)innodb_dedicated_server\t([^\r\n]*)'
            if [[ $sizing =~ $sizing_pattern && -n ${BASH_REMATCH[2]} && ${BASH_REMATCH[2]} != OFF ]]; then
                fail 112 "${prefix}cannot restore automatic InnoDB sizing online"
            fi
            ;;
    esac
    shopt -u nocasematch
    sql_value=DEFAULT
elif [[ ${paramValue} =~ ^-?([0-9]+(\.[0-9]+)?|\.[0-9]+)$ ]]; then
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

# Capture only the client's stderr. Never replay its output or the SQL.
if result=$(mysql_exec "SET GLOBAL ${paramName} = ${sql_value};" 2>&1 >/dev/null); then
    printf 'Set parameter %s\n' "$paramName"
    trap - EXIT
    exit 0
fi

# A password warning can precede the error. Only the first error line counts.
error_pattern=$'(^|\n)ERROR ([0-9]+)([^\n]*)'
if [[ ! $result =~ $error_pattern ]]; then
    fail 1 "${prefix}mysql client failure"
fi
code=${BASH_REMATCH[2]}
detail=${BASH_REMATCH[3]%$'\r'}
if [[ ${#code} != 4 || $detail != " "* ]]; then
    fail 1 "${prefix}mysql client failure"
fi

unknown_pattern="^ [(]HY000[)]( at line [0-9]+)?: Unknown system variable '$paramName'$"
if [[ $code == 1193 && ( $# == 1 || $is_loose == true ) && $detail =~ $unknown_pattern ]]; then
    printf 'Unknown parameter %s skipped\n' "$paramName"
    trap - EXIT
    exit 0
fi

# Only confirmed SET rejections allow the controller to attempt rollback.
case "$code" in
    1193|1228|1230|1231|1232|1234|1238|1292|1366)
        fail 112 "${prefix}rejected (ERROR $code)" ;;
    *)
        fail 1 "${prefix}mysql client failure (ERROR $code)" ;;
esac
