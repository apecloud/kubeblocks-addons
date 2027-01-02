#!/bin/bash

set -eo pipefail

# shellcheck source=common.sh
# shellcheck disable=SC1091
. "${TIDB_SCRIPTS_DIR:-/scripts}/common.sh"

# shellcheck disable=SC2154
build_pd_endpoints() {
    local fqdn endpoints=""

    for fqdn in ${PD_POD_FQDN_LIST//,/ }; do
        if [[ "${fqdn%%.*}" != "$KB_LEAVE_MEMBER_POD_NAME" ]]; then
            endpoints+="${endpoints:+,}$scheme://$fqdn:2379"
        fi
    done
    if [[ -n "${PD_ADDRESS:-}" ]]; then
        endpoints+="${endpoints:+,}$scheme://$PD_ADDRESS"
    fi

    printf '%s\n' "$endpoints"
}

pd_ctl() {
    # shellcheck disable=SC2086,SC2154
    /pd-ctl -u "$PD_ENDPOINTS" $extraArg "$@"
}

read_member_state() {
    local output

    if ! output=$(pd_ctl member) || ! jq -er --arg name "$KB_LEAVE_MEMBER_POD_NAME" --arg pods "$PD_POD_FQDN_LIST" '
        if (.members | type) != "array" or (.members | length) == 0 then
            error("invalid member list")
        elif all(.members[]; .name != $name) then "absent"
        else
            ($pods | split(",") | map(split(".")[0] | select(length > 0 and . != $name))) as $retained |
            (.leader.name // "") as $pd |
            (.etcd_leader.name // "") as $etcd |
            if $pd == "" then "missing PD leader"
            elif all($retained[]; . != $pd) then "PD leader \($pd) is not retained"
            elif $etcd == "" then "missing etcd leader"
            elif all($retained[]; . != $etcd) then "etcd leader \($etcd) is not retained"
            else "present" end
        end' <<< "$output" 2>/dev/null; then
        echo "unexpected pd-ctl member output: $output" >&2
        return 1
    fi
}

run_pd_member_leave() {
    local state output

    if [[ -z "${KB_LEAVE_MEMBER_POD_NAME:-}" ]]; then
        echo "KB_LEAVE_MEMBER_POD_NAME is empty" >&2
        return 1
    fi

    set_component_tls_variables
    PD_ENDPOINTS=$(build_pd_endpoints)
    if [[ -z "$PD_ENDPOINTS" ]]; then
        echo "no remaining PD endpoint" >&2
        return 1
    fi

    state=$(read_member_state) || return 1
    if [[ "$state" == "absent" ]]; then
        echo "PD member $KB_LEAVE_MEMBER_POD_NAME is already absent"
        return 0
    fi
    # Scale-in can continue after a failed switchover. Check both leaders before deletion.
    if [[ "$state" != "present" ]]; then
        echo "refusing to delete PD member $KB_LEAVE_MEMBER_POD_NAME: $state" >&2
        return 1
    fi

    # pd-ctl often exits 0 on errors, so verify the result against the member list.
    output=$(pd_ctl member delete name "$KB_LEAVE_MEMBER_POD_NAME" 2>&1) || true
    echo "member delete: $output"

    state=$(read_member_state) || return 1
    if [[ "$state" == "absent" ]]; then
        echo "member leave success"
        return 0
    fi

    echo "PD member $KB_LEAVE_MEMBER_POD_NAME is still present after delete" >&2
    return 1
}

${__SOURCED__:+false} : || return 0

run_pd_member_leave
