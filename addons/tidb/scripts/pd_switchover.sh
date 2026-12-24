#!/bin/bash

set -eo pipefail

pd_ctl() {
    # shellcheck disable=SC2086,SC2154
    /pd-ctl -u "$pdAddr" $extraArg "$@"
}

read_pd_leader() {
    pd_ctl member 2>/dev/null |
        jq -er '.leader.name | select(type == "string" and length > 0)' 2>/dev/null
}

switchover_complete() {
    if [[ -n ${KB_SWITCHOVER_CANDIDATE_NAME:-} ]]; then
        [[ $1 == "$KB_SWITCHOVER_CANDIDATE_NAME" ]]
    else
        [[ -n $1 && $1 != "$HOSTNAME" ]]
    fi
}

run_pd_switchover() {
    if [[ $KB_SWITCHOVER_ROLE != "leader" ]]; then
        echo "switchover not triggered for leader, nothing to do, exit 0."
        return 0
    fi

    # shellcheck disable=SC1091
    . "${TIDB_SCRIPTS_DIR:-/scripts}/common.sh"
    set_component_tls_variables

    local action=(resign)
    if [[ -n ${KB_SWITCHOVER_CANDIDATE_NAME:-} ]]; then
        action=(transfer "$KB_SWITCHOVER_CANDIDATE_NAME")
    fi

    # Bound retries; kbagent enforces the hard timeout on an in-flight call.
    local deadline=$((SECONDS + 15)) attempt result rc leader=""
    for attempt in 1 2 3; do
        rc=0
        result=$(pd_ctl member leader "${action[@]}" 2>&1) || rc=$?
        if [[ $rc == 0 && $result == "Success!" ]]; then
            return 0
        fi

        (( SECONDS < deadline )) || break
        leader=$(read_pd_leader) || leader=""
        switchover_complete "$leader" && return 0
        if [[ ${action[0]} == transfer && $result == *"no valid pd"* ]]; then
            break
        fi

        (( attempt < 3 && SECONDS < deadline )) || break
        sleep 1
        # An election may have finished while waiting. Never resign the new leader.
        (( SECONDS < deadline )) || break
        leader=$(read_pd_leader) || leader=""
        switchover_complete "$leader" && return 0
        (( SECONDS < deadline )) || break
    done

    case "${result,,}" in
        *password*|*token*|*secret*|*authorization*|*"private key"*|*://*@*) result="[redacted]" ;;
    esac
    printf 'PD %s failed: rc=%s result=%s leader=%s\n' "${action[0]}" "$rc" "${result:-<empty>}" "${leader:-unknown}" >&2
    return 1
}

${__SOURCED__:+false} : || return 0

run_pd_switchover
