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

    if ! output=$(pd_ctl member) || ! printf '%s\n' "$output" | jq -er --arg name "$KB_LEAVE_MEMBER_POD_NAME" '
        if (.members | type) == "array" and (.members | length) > 0 then
            if any(.members[]; .name == $name) then "present" else "absent" end
        else
            error("invalid member list")
        end' 2>/dev/null; then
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
