#!/bin/bash

function save_backup_status() {
    local res start_time checkpoint_time total_size

    # This function runs in an if condition, so errexit cannot guard these calls.
    # shellcheck disable=SC2086
    res=$(/br log status --task-name=pitr --pd "$PD_ADDRESS" $EXTRA_ARGS) || return 1
    start_time=$(awk -F': ' '/^[[:space:]]*start:/ && !seen++ {print $2}' <<< "$res") || return 1
    checkpoint_time=$(awk -F': ' '/^[[:space:]]*checkpoint\[global\]:/ && !seen++ {print $2}' <<< "$res") || return 1
    checkpoint_time=${checkpoint_time%%;*}
    [[ -n "$start_time" && -n "$checkpoint_time" ]] || return 1

    start_time=$(date -d "$start_time" -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
    checkpoint_time=$(date -d "$checkpoint_time" -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
    total_size=$(datasafed stat / | awk '/TotalSize/ && !seen++ {print $2}') || return 1
    [[ -n "$total_size" ]] || return 1

    echo "start_time: $start_time, checkpoint_time: $checkpoint_time, total_size: $total_size"
    DP_save_backup_status_info "$total_size" "$start_time" "$checkpoint_time" "" ""
}

function save_backup_status_with_retry() {
    local attempt
    for attempt in 1 2 3; do
        if save_backup_status; then
            return 0
        fi
        echo "WARN: log backup status attempt $attempt/3 failed" >&2
        if (( attempt < 3 )); then
            sleep 2
        fi
    done
    return 1
}

function handle_stop() {
    local rc=0
    trap - TERM INT
    save_backup_status || true
    # shellcheck disable=SC2086
    /br log stop --task-name=pitr --pd "$PD_ADDRESS" \
        --storage "s3://$BUCKET$DP_BACKUP_BASE_PATH?access-key=$ACCESS_KEY_ID&secret-access-key=$SECRET_ACCESS_KEY" \
        --s3.endpoint "$ENDPOINT" $EXTRA_ARGS || rc=$?
    exit "$rc"
}

function main() {
    setStorageVar
    if ! save_backup_status_with_retry; then
        # shellcheck disable=SC2086
        /br log start --task-name=pitr --pd "$PD_ADDRESS" \
            --storage "s3://$BUCKET$DP_BACKUP_BASE_PATH?access-key=$ACCESS_KEY_ID&secret-access-key=$SECRET_ACCESS_KEY" \
            --s3.endpoint "$ENDPOINT" $BR_EXTRA_ARGS || return 1
    fi

    set +x
    while true; do
        save_backup_status_with_retry || return 1
        sleep 20
    done
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

# Preserve the TiKV task on monitor failures so a restart can attach to it.
trap handle_stop TERM INT
main "$@"
