#!/bin/bash

set -euo pipefail

SCRIPTS_BASE_PATH="${SCRIPTS_BASE_PATH:-/scripts}"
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
    "")
        # An already removed member and a failed replSetGetStatus can both
        # produce an empty role. Confirm the local server is not primary.
        # shellcheck source=/dev/null
        . "$SCRIPTS_BASE_PATH/mongodb-common.sh"
        CLIENT="$(get_mongodb_client_name)"
        port="${SERVICE_PORT:-${KB_SERVICE_PORT:-27017}}"
        # mongodb_query_json splits CLUSTER_MONGO into arguments.
        [[ "$port" =~ ^[0-9]+$ ]] || {
            echo "ERROR: invalid MongoDB port." >&2
            exit 1
        }
        # shellcheck disable=SC2034
        CLUSTER_MONGO="timeout 15s $CLIENT --host 127.0.0.1 --port $port $(mongodb_tls_client_options "$CLIENT") --quiet --eval"
        result="$(mongodb_query_json '(function () {
            var r = db.adminCommand({ isMaster: 1 });
            return !!(r && r.ok === 1 && r.ismaster === false);
        })()')" || {
            rc=$?
            echo "ERROR: isMaster failed with exit code $rc." >&2
            exit "$rc"
        }
        if [[ "$result" != true ]]; then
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
