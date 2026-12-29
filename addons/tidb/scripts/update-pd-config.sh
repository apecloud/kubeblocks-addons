#!/bin/bash

set -euo pipefail

if [[ $# -eq 1 && -n "$1" ]]; then
    echo "failed to remove PD parameter $1: online removal is unsupported" >&2
    exit 112
fi

if [[ $# -ne 2 || -z "$1" ]]; then
    echo "PD config update requires a parameter name and a value" >&2
    exit 112
fi

is_explicit_pd_rejection() {
    local key=$1 output=$2 body
    if [[ "$key" == "cluster-version" ]]; then
        [[ "$output" == "Failed! [400]"*"[PD:semver:ErrSemverNewVersion]"* ||
           "$output" == "Failed! [500]"*"[PD:semver:ErrSemverNewVersion]"* ]]
        return
    fi

    if [[ "$output" == *$'\n'* || "$output" != 'Failed to set config: [400] "'*\" ]]; then
        return 1
    fi

    body=${output#'Failed to set config: [400] "'}
    body=${body%\"}

    case "$body" in
        "[PD:server:ErrConfiguration]"* | \
        "[PD:placement:ErrRuleContent]"*)
            return 0
            ;;
        "[PD:"*)
            return 1
            ;;
        "config item "*" not found" | \
        "config prefix "*" not found" | \
        "cannot update config prefix "* | \
        "only support changing log level" | \
        "need to clean up TTL first for "* | \
        "json: "* | \
        "invalid character "* | \
        "unexpected end of JSON input" | \
        "invalid syntax" | \
        "time: "* | \
        "invalid size: "* | \
        "invalid suffix: "* | \
        "tolerant-size-ratio should be non-negative" | \
        "low-space-ratio should "* | \
        "high-space-ratio should "* | \
        "leader-schedule-policy "*" is invalid" | \
        "slow-store-evicting-affected-store-ratio-threshold is not set" | \
        "disable-"*" has already been deprecated" | \
        "store-balance-rate has already been deprecated" | \
        "isolation-level must be one of location-labels or empty" | \
        *' does not match format \"^'*'\"' | \
        "cannot disable placement rules with TiFlash nodes" | \
        "cannot update MaxReplicas, "* | \
        "cannot to update replication config, "* | \
        "key-type "*" is invalid" | \
        "server-memory-limit should between "* | \
        "server-memory-limit-gc-trigger should between "* | \
        "gc-tuner-threshold should between "* | \
        "log level "*" is illegal" | \
        "input value "*" is illegal" | \
        "invalid replication mode: "* | \
        "[keyspace] check-region-split-interval should "*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# shellcheck source=common.sh
# shellcheck disable=SC1091
. /scripts/common.sh

set_component_tls_variables

key=$1
# "--" keeps values such as "-1" from being parsed as pd-ctl flags.
args=(-- "$key" "$2")
if [[ "$key" == "cluster-version" ]]; then
    # cluster-version is a pd-ctl subcommand and must stay before "--".
    args=(cluster-version -- "$2")
fi

# pd-ctl often exits 0 on errors, so check its reply.
# The reply can contain the submitted value, so never print it.
# shellcheck disable=SC2086,SC2154
if ! output=$(/pd-ctl -u "$pdAddr" $extraArg config set "${args[@]}" 2>&1); then
    echo "failed to set PD parameter $key: pd-ctl exited with an error" >&2
    exit 1
fi

# pd-ctl v7.5+ appends the server message to the cluster-version reply.
if [[ "$output" == "Success!" || ("$key" == "cluster-version" && "$output" == "Success! "*) ]]; then
    exit 0
fi

if is_explicit_pd_rejection "$key" "$output"; then
    echo "failed to set PD parameter $key: rejected by PD" >&2
    exit 112
fi

echo "failed to set PD parameter $key: pd-ctl did not report success" >&2
exit 1
