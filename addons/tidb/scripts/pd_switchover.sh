#!/bin/bash

set -eo pipefail

pd_ctl() {
    # shellcheck disable=SC2086,SC2154
    /pd-ctl -u "$pdAddr" $extraArg "$@"
}

read_pd_leader() {
    local members state
    # pd-ctl can print errors to stdout and exit zero. A valid election gap yields no name.
    if ! members=$(pd_ctl member) ||
        ! state=$(jq -r --arg pods "${PD_POD_FQDN_LIST:-}" --arg self "$HOSTNAME" \
            --argjson seed "$1" --arg candidate "${KB_SWITCHOVER_CANDIDATE_NAME:-}" '
            (.leader.name | select(type == "string" and length > 0)) as $leader |
            ($pods | split(",") | map(split(".")[0] | select(length > 0))) as $retained |
            if $candidate == "" and $leader == $self and all($retained[]; . != $self) then
                [$retained[] as $pod | select(any(.members[]?; .name == $pod)) | $pod] as $targets |
                (if ($targets | length) > 0 then $targets[$seed % ($targets | length)] else "" end) as $target |
                [$leader, $target] | @tsv
            else $leader end' <<< "$members" 2>/dev/null); then
        [[ -z $members ]] || printf '%s\n' "$members" >&2
        return 1
    fi
    printf '%s\n' "$state"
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

    local action=(resign) target seed

    # Controllers do not retry failed switchovers. Switchover OpsRequests fail
    # immediately, while scale-in and rolling updates log the error and continue.
    # Backports to 1.1 and 1.0 also need this 6s budget for PD election gaps (503/EOF).
    # Without an explicit candidate, only act while this pod is the known leader.
    local deadline=$((SECONDS + 6)) result="" rc="" leader
    while :; do
        seed=$RANDOM
        read -r leader target <<< "$(read_pd_leader "$seed")"
        switchover_complete "$leader" && return 0
        (( SECONDS < deadline )) || break

        if [[ -n ${KB_SWITCHOVER_CANDIDATE_NAME:-} || ( -n $leader && $leader == "$HOSTNAME" ) ]]; then
            target=${KB_SWITCHOVER_CANDIDATE_NAME:-$target}
            if [[ -n $target ]]; then
                action=(transfer "$target")
            else
                action=(resign)
            fi
            rc=0
            result=$(pd_ctl member leader "${action[@]}" 2>&1) || rc=$?
            if [[ $rc == 0 && $result == "Success!" ]]; then
                return 0
            fi

            read -r leader target <<< "$(read_pd_leader "$seed")"
            switchover_complete "$leader" && return 0
        elif [[ -z $rc ]]; then
            # Only wait out an election if we already attempted a switchover.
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
