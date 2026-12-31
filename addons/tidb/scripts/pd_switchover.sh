#!/bin/bash

set -eo pipefail

pd_ctl() {
    # shellcheck disable=SC2086,SC2154
    /pd-ctl -u "$pdAddr" $extraArg "$@"
}

read_pd_leader() {
    local members
    # pd-ctl can print errors to stdout and exit zero. A valid election gap yields no name.
    if ! members=$(pd_ctl member) ||
        ! jq -r '.leader.name | select(type == "string" and length > 0)' <<< "$members" 2>/dev/null; then
        [[ -z $members ]] || printf '%s\n' "$members" >&2
        return 1
    fi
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

    # Controllers do not retry failed switchovers. Switchover OpsRequests fail
    # immediately, while scale-in and rolling updates log the error and continue.
    # Backports to 1.1 and 1.0 also need this 6s budget for PD election gaps (503/EOF).
    # With no known leader, fail before the first resign. Afterward, wait without
    # reissuing resign until leadership is known.
    # Once controllers retry, drop this loop but keep idempotency and the resign guard.
    local deadline=$((SECONDS + 6)) result="" rc="" leader
    while :; do
        leader=$(read_pd_leader) || leader=""
        switchover_complete "$leader" && return 0
        (( SECONDS < deadline )) || break

        # Resign acts on the current leader. Never issue it while leadership is unknown.
        if [[ ${action[0]} == transfer || ( -n $leader && $leader == "$HOSTNAME" ) ]]; then
            rc=0
            result=$(pd_ctl member leader "${action[@]}" 2>&1) || rc=$?
            if [[ $rc == 0 && $result == "Success!" ]]; then
                return 0
            fi

            leader=$(read_pd_leader) || leader=""
            switchover_complete "$leader" && return 0
        elif [[ -z $rc ]]; then
            # Only wait out an election if we already tried to resign.
            break
        fi

        (( SECONDS < deadline )) || break
        sleep 1
    done

    printf 'PD %s failed: rc=%s result=%s leader=%s\n' "${action[0]}" "${rc:-n/a}" "${result:-<empty>}" "${leader:-unknown}" >&2
    return 1
}

${__SOURCED__:+false} : || return 0

run_pd_switchover
