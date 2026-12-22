#!/bin/bash

set -euo pipefail

SYNCERCTL="${SYNCERCTL:-/tools/syncerctl}"

if [[ -z "${KB_LEAVE_MEMBER_POD_NAME:-}" ]]; then
    echo "ERROR: KB_LEAVE_MEMBER_POD_NAME is required." >&2
    exit 1
fi

"$SYNCERCTL" leave --instance "$KB_LEAVE_MEMBER_POD_NAME"
