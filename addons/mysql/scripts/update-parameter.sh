#!/bin/bash

function mysql_exec() {
    local query="$1"
    mysql --user="${MYSQL_ADMIN_USER}" --password="${MYSQL_ADMIN_PASSWORD}" --host=127.0.0.1 -P 3306 -NBe "${query}"
}

paramName="${1:?missing param name}"
if (( $# > 2 )); then
    echo "expected a parameter name and optional value" >&2
    exit 1
fi
paramValue=${2-}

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

# Only a single argument requests the server default. A literal DEFAULT
# or an empty second argument is still a string assignment.
if (( $# == 1 )); then
    # DEFAULT cannot reproduce sizing calculated at startup by InnoDB.
    # Servers without this startup option return no row.
    case "$paramName" in
        innodb_buffer_pool_size|innodb_redo_log_capacity)
            if ! sizing=$(mysql_exec "SHOW GLOBAL VARIABLES WHERE Variable_name = 'innodb_dedicated_server';" 2>/dev/null); then
                echo "Cannot determine InnoDB sizing mode" >&2
                exit 1
            fi
            if [[ -n $sizing && $sizing != $'innodb_dedicated_server\tOFF' ]]; then
                echo "Cannot restore automatic InnoDB sizing online" >&2
                exit 1
            fi
            ;;
    esac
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

if ret=$(mysql_exec "SET GLOBAL ${paramName} = ${sql_value};" 2>&1); then
    printf 'Set parameter %s\n' "$paramName"
    exit 0
fi

# Ignore only a server report that this exact variable does not exist.
# loose_ options are optional even at startup. An ordinary SET must fail.
error_line=$(grep -m 1 '^ERROR ' <<< "$ret" || true)
if [[ $error_line == "ERROR 1193 (HY000)"*": Unknown system variable '$paramName'" ]]; then
    if (( $# == 1 )) || [[ $is_loose == true ]]; then
        printf 'Unknown parameter %s skipped\n' "$paramName"
        exit 0
    fi
fi

# Server messages can contain the submitted value.
error_code="mysql client failure"
if [[ $error_line =~ ^ERROR\ [0-9]+ ]]; then
    error_code=${BASH_REMATCH[0]}
fi
printf 'Failed to set parameter %s (%s)\n' "$paramName" "$error_code" >&2
exit 1
