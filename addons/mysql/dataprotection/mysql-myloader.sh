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

# Common myloader arguments.
params="--threads=$threads"
# DROP, FAIL(default), NONE, TRUNCATE and DELETE
if [ -n "$drop_table" ]; then
  params="${params} -o $drop_table"
fi
if [ "${no_data}" = "true" ]; then
  params="${params} --no-data"
fi

if [ -z "${databasePairs}" ]; then
  # No database mapping: restore everything in a single streaming pass,
  # exactly like the default behavior.
  if [ -n "${tables}" ]; then
    params="${params} -T ${tables}"
  fi
  echo "parameters: $params"
  datasafed pull -d zstd-fastest "${DP_BACKUP_NAME}.mydumper.zst" - | myloader --stream \
    -h ${DP_DB_HOST} -u ${MYSQL_ADMIN_USER} -p ${MYSQL_ADMIN_PASSWORD} -P ${DP_DB_PORT} \
    --regex '^(?!(kubeblocks\.kb_health_check$))' \
    ${params}
  exit 0
fi

# Database mapping requested. Tables are required so that we know which
# database each table belongs to. Tables from a mapped source database are
# restored into its target database in a dedicated myloader run; all other
# tables are restored with their original database name. Each run pulls the
# backup stream again, so nothing is downloaded to a local file up front.
if [ -z "${tables}" ]; then
  echo "databasePairs requires tables (for instance: test.test,db2.t1)" >&2
  exit 1
fi

databasePairs="${databasePairs// /}"
tables="${tables// /}"

declare -A pair_target=()
declare -A tables_by_source=()
native_tables=()
pairs=()

IFS=',' read -ra raw_pairs <<< "${databasePairs}"
for pair in "${raw_pairs[@]}"; do
  [ -z "${pair}" ] && continue
  if [[ "${pair}" != *:* ]]; then
    echo "invalid databasePairs entry '${pair}', expected source:target" >&2
    exit 1
  fi
  source_db="${pair%%:*}"
  target_db="${pair#*:}"
  if [ -z "${source_db}" ] || [ -z "${target_db}" ]; then
    echo "invalid databasePairs entry '${pair}', expected source:target" >&2
    exit 1
  fi
  if [ -n "${pair_target[$source_db]+x}" ]; then
    echo "duplicate source database '${source_db}' in databasePairs" >&2
    exit 1
  fi
  pair_target["${source_db}"]="${target_db}"
  pairs+=("${source_db}")
done

IFS=',' read -ra raw_tables <<< "${tables}"
for table in "${raw_tables[@]}"; do
  [ -z "${table}" ] && continue
  if [[ "${table}" != *.* ]]; then
    echo "invalid table '${table}', expected db.table" >&2
    exit 1
  fi
  source_db="${table%%.*}"
  if [ -n "${pair_target[$source_db]+x}" ]; then
    if [ -n "${tables_by_source[$source_db]+x}" ]; then
      tables_by_source["${source_db}"]="${tables_by_source[$source_db]},${table}"
    else
      tables_by_source["${source_db}"]="${table}"
    fi
  else
    native_tables+=("${table}")
  fi
done

# Run one fresh restore. A dedicated working directory is used because
# myloader extracts the stream into <cwd>/import-<timestamp>.
run_myloader() {
  local workdir
  workdir=$(mktemp -d "${TMPDIR:-/tmp}/myloader-work.XXXXXX")
  echo "run myloader ${params} $*"
  if ! ( cd "${workdir}" && datasafed pull -d zstd-fastest "${DP_BACKUP_NAME}.mydumper.zst" - | myloader --stream \
      -h ${DP_DB_HOST} -u ${MYSQL_ADMIN_USER} -p ${MYSQL_ADMIN_PASSWORD} -P ${DP_DB_PORT} \
      --regex '^(?!(kubeblocks\.kb_health_check$))' \
      ${params} "$@" ); then
    rm -rf "${workdir}"
    return 1
  fi
  rm -rf "${workdir}"
}

for source_db in "${pairs[@]}"; do
  target_db="${pair_target[$source_db]}"
  table_list="${tables_by_source[$source_db]:-}"
  if [ -z "${table_list}" ]; then
    echo "warning: no tables listed for mapped database '${source_db}', skip ${source_db}:${target_db}" >&2
    continue
  fi
  echo "restore mapped database ${source_db} -> ${target_db}, tables: ${table_list}"
  run_myloader -s "${source_db}" -B "${target_db}" -T "${table_list}"
done

if [ ${#native_tables[@]} -gt 0 ]; then
  native_list=$(IFS=','; echo "${native_tables[*]}")
  echo "restore tables without database mapping: ${native_list}"
  run_myloader -T "${native_list}"
fi
