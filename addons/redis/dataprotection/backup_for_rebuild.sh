#!/bin/bash
set -e
set -o pipefail

# if the script exits with a non-zero exit code, touch a file to indicate that the backup failed,
# the sync progress container will check this file and exit if it exists
function handle_exit() {
    exit_code=$?
    if [ $exit_code -ne 0 ]; then
        echo "failed with exit code $exit_code"
        touch "${DP_BACKUP_INFO_FILE}.exit"
        exit 1
    fi
}
trap handle_exit EXIT

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
# Redis 5 instances cannot rejoin the cluster after being rebuilt yet, fail before the original volume is replaced.
if [ "${SERVICE_VERSION%%.*}" = "5" ]; then
  echo "ERROR: rebuilding instance from backup is not supported for Redis 5"
  exit 1
fi
cd ${DATA_DIR}
if [ -f ./nodes.conf ]; then
  datasafed push ./nodes.conf "nodes.conf"
fi
datasafed push ./users.acl "users.acl"
echo "INFO: save data file successfully"
TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
echo "{\"totalSize\":\"$TOTAL_SIZE\"}" >"${DP_BACKUP_INFO_FILE}" && sync
