#!/bin/bash

setStorageVar

restore_ts=$(date -d "$DP_RESTORE_TIME" -u '+%Y-%m-%d %H:%M:%S %z')
# shellcheck disable=SC2086
/br restore point --restored-ts "$restore_ts" --pd "$PD_ADDRESS" \
    --storage "$(buildStorageURL "$DP_BACKUP_ROOT_PATH/$DP_BACKUP_NAME")" \
    --full-backup-storage "$(buildStorageURL "$DP_BACKUP_ROOT_PATH/$DP_BASE_BACKUP_NAME")" \
    --s3.endpoint "$ENDPOINT" $BR_EXTRA_ARGS
