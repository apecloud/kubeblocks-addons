#!/bin/bash

set -euo pipefail

if [[ $# -ne 2 || -z "$1" ]]; then
    echo "PD config update requires a parameter name and a value; online removal is unsupported" >&2
    exit 1
fi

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
if [[ "$output" != "Success!" && ! ("$key" == "cluster-version" && "$output" == "Success! "*) ]]; then
    echo "failed to set PD parameter $key: pd-ctl did not report success" >&2
    exit 1
fi
