#!/bin/bash

setStorageVar

# shellcheck disable=SC2086
/br restore full --pd "$PD_ADDRESS" --storage "$(buildStorageURL "$DP_BACKUP_BASE_PATH")" --s3.endpoint "$ENDPOINT" $BR_EXTRA_ARGS --with-sys-table
