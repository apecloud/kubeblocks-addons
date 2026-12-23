# shellcheck disable=SC2148
set -o pipefail
export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
trap handle_exit EXIT
cd ${DATA_DIR}
START_TIME=$(get_current_time)
# TODO: flush data and locked write, otherwise data maybe inconsistent
# NOTE: if files changed during taring, the exit code will be 1 when it ends.
tar -cvf - ./ | datasafed push -z zstd-fastest - "${DP_BACKUP_NAME}.tar.zst"
pipe_status=("${PIPESTATUS[@]}")
if [ "${pipe_status[0]}" -gt 1 ] || [ "${pipe_status[1]}" -ne 0 ]; then
  echo "failed to back up data files, tar exit code: ${pipe_status[0]}, datasafed exit code: ${pipe_status[1]}"
  exit 1
fi
rm -rf mongodb.backup
# stat and save the backup information
stat_and_save_backup_info "$START_TIME"
