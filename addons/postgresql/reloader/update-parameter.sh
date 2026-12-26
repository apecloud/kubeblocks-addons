#!/bin/sh
set -eu

parse_yaml_array() {
    file="$1"
    [ -f "$file" ] && grep "^- " "$file" | sed 's/^- //' | sed 's/^["'\'']//' | sed 's/["'\'']$//'
}

in_array() {
    target="$1"
    shift
    items="$*"

    for item in $items; do
        [ "$item" = "$target" ] && return 0
    done
    return 1
}

# Call the local patroni REST API and propagate failures: a connection error or
# a non-2xx response must fail the reconfigure action instead of reporting
# success while the parameter change was never applied.
patroni_api() {
    method="$1"
    endpoint="$2"
    shift 2

    if ! response=$(curl -s -m 30 -w "\n%{http_code}" -X "$method" "$@" "http://localhost:8008${endpoint}"); then
        echo "ERROR: cannot reach patroni API: ${method} ${endpoint}" >&2
        return 1
    fi
    http_code=$(printf '%s\n' "$response" | tail -n 1)
    case "$http_code" in
        2*) return 0 ;;
        *)
            echo "ERROR: patroni API ${method} ${endpoint} failed with HTTP ${http_code}" >&2
            return 1
            ;;
    esac
}

update_parameter() {
    SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
    BOOTSTRAP_FILE="${SCRIPT_DIR}/restart-parameter.yaml"
    PATRONI_PARAMS_FILE="${SCRIPT_DIR}/patroni-parameter.yaml"

    restart_params=$(parse_yaml_array "$BOOTSTRAP_FILE")
    patroni_params=$(parse_yaml_array "$PATRONI_PARAMS_FILE")

    command="reload"
    paramName="${1:?missing param name}"
    if [ "$#" -gt 2 ]; then
        echo "expected a parameter name and optional value" >&2
        return 1
    fi
    paramValue=${2-}
    case "$paramValue" in
        \'*\')
            paramValue=${paramValue#\'}
            paramValue=${paramValue%\'}
            ;;
    esac

    # Patroni removes a setting on JSON null. Keep every supplied value
    # (including the string "null") a JSON string.
    if [ "$#" -eq 1 ]; then
        json_params=$(jq -n --arg k "$paramName" '{($k): null}')
    else
        json_params=$(jq -n --arg k "$paramName" --arg v "$paramValue" '{($k): $v}')
    fi
    if ! in_array "$paramName" "$patroni_params"; then
        json_params=$(printf '%s' "$json_params" | jq '{postgresql: {parameters: .}}')
    fi

    in_array "$paramName" "$restart_params" && command="restart"

    patroni_api PATCH /config -H "Content-Type: application/json" --data "$json_params"

    if [ "$command" = "restart" ]; then
        patroni_api POST /restart
    else
        patroni_api POST /reload
    fi
}

# if test by shell spec include, just return 0
if [ "${__SOURCED__:+x}" ]; then
  return 0
fi

update_parameter "$@"
