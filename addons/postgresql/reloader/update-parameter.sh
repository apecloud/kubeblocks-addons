#!/bin/sh

is_safe_param_name() {
    case "$1" in
        ''|[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*)
            return 1 ;;
    esac
    [ "${#1}" -le 128 ]
}

# Only validated names and fixed messages (optionally with a numeric HTTP
# status) may reach the diagnostic descriptor reserved for KBAgent.
emit_diag() {
    printf '%s%s\n' "${safe_param:+$safe_param: }" "$1" >&3
    diag_sent=1
}

fail() {
    emit_diag "$2"
    exit "$1"
}

on_exit() {
    rc=$?
    # Bash 3.2 can enter this trap with status 0 after a nounset error.
    if { [ "$completed" -eq 0 ] || [ "$rc" -ne 0 ]; } && [ "$diag_sent" -eq 0 ]; then
        fail 1 "unexpected internal error during parameter update"
    fi
}

parse_yaml_array() {
    file=$1
    [ -f "$file" ] && [ -r "$file" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            '- '*) item=${line#- } ;;
            *) continue ;;
        esac
        case "$item" in
            \'*\') item=${item#\'}; item=${item%\'} ;;
            \"*\") item=${item#\"}; item=${item%\"} ;;
        esac
        if [ -n "$item" ]; then
            printf '%s\n' "$item"
        fi
    done < "$file"
}

in_array() {
    case "$nl$2$nl" in
        *"$nl$1$nl"*) return 0 ;;
        *) return 1 ;;
    esac
}

patroni_api() {
    method=$1
    endpoint=$2
    shift 2

    if ! response=$(curl -s -m 30 -w "\n%{http_code}" -X "$method" "$@" "http://localhost:8008${endpoint}" 3>&-); then
        if [ "$method" = PATCH ]; then
            fail 1 "cannot reach Patroni API: PATCH /config"
        fi
        fail 1 "PATCH /config committed; cannot reach Patroni: POST $endpoint"
    fi

    http_code=${response##*"$nl"}
    case "$http_code" in
        2[0123456789][0123456789]) return 0 ;;
        [0123456789][0123456789][0123456789]) ;;
        *)
            if [ "$method" = PATCH ]; then
                fail 1 "Patroni PATCH /config returned invalid status"
            fi
            fail 1 "PATCH /config committed; POST $endpoint returned invalid status"
            ;;
    esac

    # Once PATCH succeeds, even a rejected restart cannot undo the DCS write.
    if [ "$method" = POST ]; then
        fail 1 "PATCH /config committed; Patroni POST $endpoint failed with HTTP $http_code"
    fi
    # Only definite rejections request rollback. A 409 can mask a DCS timeout.
    case "$http_code" in
        408|409|429) ;;
        4??) fail 112 "Patroni PATCH /config rejected with HTTP $http_code" ;;
    esac
    fail 1 "Patroni PATCH /config failed with HTTP $http_code"
}

update_parameter() (
    set -eu
    exec 3>&2 2>/dev/null
    safe_param=''
    completed=0
    diag_sent=0
    trap on_exit EXIT

    [ -n "${1-}" ] || fail 112 "missing parameter name"
    is_safe_param_name "$1" || fail 112 "invalid parameter name"
    safe_param=$1
    [ "$#" -le 2 ] || fail 112 "expected a parameter name and an optional value"

    nl='
'
    case "$0" in
        */*) script_dir=${0%/*} ;;
        *) script_dir=. ;;
    esac
    if ! restart_params=$(parse_yaml_array "$script_dir/restart-parameter.yaml") ||
       ! patroni_params=$(parse_yaml_array "$script_dir/patroni-parameter.yaml") ||
       [ -z "$restart_params" ] || [ -z "$patroni_params" ]; then
        fail 1 "failed to load parameter metadata"
    fi

    value=''
    filter='{($k): null}'
    if [ "$#" -eq 2 ]; then
        value=$2
        case "$value" in
            \'*\')
                value=${value#\'}
                value=${value%\'}
                ;;
        esac
        filter='{($k): $v}'
    fi
    if ! in_array "$safe_param" "$patroni_params"; then
        filter="{postgresql: {parameters: $filter}}"
    fi
    if ! json_params=$(jq -cn --arg k "$safe_param" --arg v "$value" "$filter" 3>&-) ||
       [ -z "$json_params" ]; then
        fail 1 "failed to encode parameter payload"
    fi

    patroni_api PATCH /config -H "Content-Type: application/json" --data "$json_params"
    if in_array "$safe_param" "$restart_params"; then
        patroni_api POST /restart
    else
        patroni_api POST /reload
    fi
    completed=1
    exit 0
)

# Allow ShellSpec to source the helpers without invoking the action.
if [ "${__SOURCED__:+x}" ]; then
    return 0
fi

update_parameter "$@"
