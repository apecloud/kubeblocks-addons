#!/bin/bash

set -euo pipefail

SCRIPTS_BASE_PATH="${SCRIPTS_BASE_PATH:-/scripts}"
SYNCERCTL="${SYNCERCTL:-/tools/syncerctl}"

if [[ -z "${KB_LEAVE_MEMBER_POD_NAME:-}" ]]; then
    echo "ERROR: KB_LEAVE_MEMBER_POD_NAME is required." >&2
    exit 1
fi

rc=0
role="$(timeout 5s "$SYNCERCTL" getrole)" || rc=$?
if (( rc != 0 )); then
    echo "ERROR: syncerctl getrole failed with exit code $rc." >&2
    exit "$rc"
fi

case "$role" in
    secondary|recovering|startup|startup2|rollback|removed|arbiter) ;;
    "")
        # An already removed member and a failed replSetGetStatus can both
        # produce an empty role. Confirm the local server is not primary.
        # shellcheck source=/dev/null
        . "$SCRIPTS_BASE_PATH/mongodb-common.sh"
        client="$(get_mongodb_client_name)"
        read -r -a tls_opts <<< "$(mongodb_tls_client_options "$client")"
        output="$(timeout 15s "$client" --host 127.0.0.1 --port "${SERVICE_PORT:-${KB_SERVICE_PORT:-27017}}" \
            ${tls_opts[@]+"${tls_opts[@]}"} --quiet --eval '
                var r = db.adminCommand({ isMaster: 1 });
                print("__KB_LEAVE_ISMASTER__" + (r && r.ok === 1 && r.ismaster === false ? "non-primary" : "unsafe"));
            ')" || {
            rc=$?
            [[ -z "$output" ]] || printf '%s\n' "$output" >&2
            echo "ERROR: isMaster failed with exit code $rc." >&2
            exit "$rc"
        }

        count=0
        result=''
        while IFS= read -r line; do
            if [[ "$line" == __KB_LEAVE_ISMASTER__* ]]; then
                count=$((count + 1))
                result="$line"
            else
                printf '%s\n' "$line" >&2
            fi
        done <<< "$output"
        if [[ "$count" -ne 1 || "$result" != __KB_LEAVE_ISMASTER__non-primary ]]; then
            echo "ERROR: local isMaster did not confirm a non-primary member." >&2
            exit 1
        fi
        ;;
    *)
        echo "ERROR: refusing to leave with member role '$role'." >&2
        exit 1
        ;;
esac

"$SYNCERCTL" leave --instance "$KB_LEAVE_MEMBER_POD_NAME"
