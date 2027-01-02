# shellcheck shell=bash
set -e -o pipefail

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"

function truncate_aof() {
  local restore_time=$1 seq=$2 entries=$3 first_line
  # Only an initially empty volume can safely supply missing download paths.
  if [[ -z "$entries" && -z "$res" ]]; then
    entries=$(find "$DATA_DIR" -mindepth 2 -maxdepth 2 -type f -printf '%P\n')
  fi

  # A previous restore can leave another incremental file with the same sequence.
  local path files=()
  while IFS= read -r path; do
    path=${path#./}
    if [[ "$path" == */*."$seq".incr.aof && "$path" != */*/* && "$path" != ../* ]]; then
      files+=("$path")
    fi
  done <<< "$entries"
  if [[ ${#files[@]} -ne 1 || ! -f "$DATA_DIR/${files[0]}" ]]; then
    DP_error_log "Expected one incremental AOF for sequence $seq"
    return 1
  fi
  local incr_file="$DATA_DIR/${files[0]}"
  local manifest="${files[0]%."$seq".incr.aof}.manifest"
  if ! grep -Fxq -e "$manifest" -e "./$manifest" <<< "$entries" ||
     [[ $(awk '$5 == "type" && $6 == "i" {print $2}' "$DATA_DIR/$manifest") != "${incr_file##*/}" ]]; then
    DP_error_log "Incremental AOF does not match $manifest"
    return 1
  fi

  # Redis refuses to truncate at offset zero. Only inspect the first annotation
  # and let Redis parse the binary RESP payloads.
  IFS= read -r -n 32 first_line < "$incr_file" || true
  if [[ "$first_line" =~ ^#TS:([0-9]+)$'\r'$ ]] && (( 10#${BASH_REMATCH[1]} > restore_time )); then
    : > "$incr_file" || return 1
  else
    redis-check-aof --truncate-to-timestamp "$restore_time" "$incr_file" || return 1
  fi
  redis-check-aof "$DATA_DIR/$manifest"
}

function get_files_to_restore() {
  local restore_time filename
  restore_time=$(date -d "$DP_RESTORE_TIME" +%s) || return 1

  # A failed listing may still emit a plausible but stale archive. Read to
  # EOF so pipefail distinguishes that from a successful large listing.
  if ! filename=$(datasafed list / | sort -Vr | awk -v rt="$restore_time" -F '.' '
      !selected && $1 <= rt {print; selected=1}'); then
    DP_error_log "Failed to list PITR archives"
    return 1
  fi
  if [ -z "$filename" ]; then
    DP_error_log "No backup found for the given restore time: $DP_RESTORE_TIME"
    return 1
  fi

  # Backup names are <base timestamp>.<sequence>.dir/ or .tar.zst.
  local suffix=${filename#*.} entries
  case "$filename" in
  *.dir/)
    DP_log "Pull directory: $filename"
    entries=$(DP_pull_directory "$filename" "$DATA_DIR")
    ;;
  *.tar.zst)
    echo "Pull aof_file: $filename"
    entries=$(datasafed pull -d zstd-fastest "${filename}" - | tar -xvf - -C "${DATA_DIR}/")
    ;;
  *)
    DP_error_log "Unknown aof_file type: $filename"
    return 1
    ;;
  esac || return 1

  truncate_aof "$restore_time" "${suffix%%.*}" "$entries"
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

get_files_to_restore || exit 1

chmod -R 777 "${DATA_DIR}"
rm -rf ${data_protection_file} && sync
DP_log "Restore complete."
