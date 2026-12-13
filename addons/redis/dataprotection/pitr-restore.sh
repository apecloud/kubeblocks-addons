# shellcheck shell=bash
set -e -o pipefail

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"

function truncate_aof() {
  local aof_file=$(find "$DATA_DIR" -type f -name "*.aof" | sort -r | head -n 1)
  local temp_file="${aof_file}.tmp"
  local found=false
  local restore_time=$(date -d "$DP_RESTORE_TIME" +%s)
  touch "$temp_file"
  while IFS= read -r line; do
    if [[ "$line" == \#TS:* ]]; then
      local timestamp=$(echo ${line#\#TS:} | tr -d '\r')
      if ((${timestamp} > ${restore_time})); then
        found=true
        break
      fi
    fi
    echo "$line" >>"$temp_file"
  done <"$aof_file"

  if [ "$found" = true ]; then
    DP_log "Truncate aof file: $aof_file"
    mv "$temp_file" "$aof_file"
  else
    rm "$temp_file"
  fi
}

function get_files_to_restore() {
  local restore_time filename
  restore_time=$(date -d "$DP_RESTORE_TIME" +%s)
  # A failed listing may still emit a plausible but stale archive. Read to
  # EOF so pipefail distinguishes that from a successful large listing.
  if ! filename=$(datasafed list / | sort -Vr | awk -v rt="$restore_time" -F '.' '
      !selected && $1 <= rt {print; selected=1}'); then
    DP_error_log "Failed to list PITR archives"
    exit 1
  fi
  if [ -z "$filename" ]; then
    DP_error_log "No backup found for the given restore time: $DP_RESTORE_TIME"
    exit 1
  fi

  case "$filename" in
  *.dir/)
    DP_log "Pull directory: $filename"
    DP_pull_directory "${filename}" "${DATA_DIR}"
    ;;
  *.tar.zst)
    echo "Pull aof_file: $filename"
    datasafed pull -d zstd-fastest "${filename}" - | tar -xvf - -C "${DATA_DIR}/"
    ;;
  *)
    DP_error_log "Unknown aof_file type: $filename"
    exit 1
    ;;
  esac
}

mkdir -p ${DATA_DIR}
res=$(find ${DATA_DIR} -type f)
data_protection_file=${DATA_DIR}/.kb-data-protection
if [ -n "${res}" ] && [ ! -f ${data_protection_file} ]; then
  DP_error "${DATA_DIR} is not empty! Please make sure that the directory is empty before restoring the backup."
  exit 1
fi
# touch placeholder file
touch ${data_protection_file}

get_files_to_restore
truncate_aof

chmod -R 777 "${DATA_DIR}"
rm -rf ${data_protection_file} && sync
DP_log "Restore complete."
