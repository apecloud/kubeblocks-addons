#!/bin/bash
set -e
set -o pipefail
export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"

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
if [ -z "$threads" ]; then
  threads=4
fi
normalize_boolean() {
  case "$2" in
    1|t|T|true|True|TRUE) echo true ;;
    0|f|F|false|False|FALSE|'') echo false ;;
    *) echo "invalid boolean value for $1" >&2; return 1 ;;
  esac
}
trx_tables=$(normalize_boolean trx_tables "$trx_tables")
no_data=$(normalize_boolean no_data "$no_data")

set -- "--threads=$threads" --triggers --routines
if [ -n "$tables" ]; then
  set -- "$@" -T "$tables"
fi
if [ "$trx_tables" = true ]; then
  set -- "$@" --trx-tables
fi
if [ "$no_data" = true ]; then
  set -- "$@" --no-data
fi
if [ -n "$databases" ]; then
  set -- "$@" -B "$databases"
fi

echo "parameters: $*"

mydumper -h "$DP_DB_HOST" -u "$DP_DB_USER" -p "$DP_DB_PASSWORD" -P "$DP_DB_PORT" \
  --stream --build-empty-files --chunk-filesize 256 "$@" \
  2> >(tee /tmp/mydumper.log >&2) | datasafed push -z zstd-fastest - "/${DP_BACKUP_NAME}.mydumper.zst"

TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
echo "{\"totalSize\":\"$TOTAL_SIZE\"}" >"${DP_BACKUP_INFO_FILE}"