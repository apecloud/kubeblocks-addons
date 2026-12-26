#!/bin/bash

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

set -eo pipefail
meta_ep=${NEBULA_METAD_SVC%%,*}
if [ -z "${meta_ep//[[:space:]]/}" ]; then
  echo "NEBULA_METAD_SVC is empty" >&2
  exit 1
fi
load_s3_config
br backup full --meta "$meta_ep" --storage "$(storage_uri)" "${S3_ARGS[@]}" 2>&1 | redact_br_output

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH=${DP_BACKUP_BASE_PATH}
TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
echo "{\"totalSize\":\"$TOTAL_SIZE\"}" >"${DP_BACKUP_INFO_FILE}" && sync
