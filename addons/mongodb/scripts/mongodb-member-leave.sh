#!/bin/bash

set -euo pipefail

SYNCERCTL="${SYNCERCTL:-/tools/syncerctl}"

if [[ -z "${KB_LEAVE_MEMBER_POD_NAME:-}" ]]; then
    echo "ERROR: KB_LEAVE_MEMBER_POD_NAME is required." >&2
    exit 1
fi

role="$(timeout 5s "$SYNCERCTL" getrole)" || {
    rc=$?
    echo "ERROR: syncerctl getrole failed with exit code $rc." >&2
    exit "$rc"
}

case "$role" in
    secondary|recovering|startup|startup2|rollback|removed|arbiter) ;;
    *)
        echo "ERROR: refusing to leave with member role '$role'." >&2
        exit 1
        ;;
esac

"$SYNCERCTL" leave --instance "$KB_LEAVE_MEMBER_POD_NAME"
