#!/bin/bash
set -e
set -o pipefail
export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
export PGPASSWORD=${DP_DB_PASSWORD}
BACKUP_DIR=$BACKUP_DIR/${DP_BACKUP_NAME}
psql_cmd="psql -h ${DP_DB_HOST} -U ${DP_DB_USER} -p ${DP_DB_PORT}"
mkdir -p $BACKUP_DIR
trap "[ -d $BACKUP_DIR ] && rm -rf $BACKUP_DIR" EXIT

function remote_file_exists() {
    local out=$(datasafed list $1)
    if [ "${out}" == "$1" ]; then
        echo "true"
        return
    fi
    echo "false"
}

if [ $(remote_file_exists "${DP_BACKUP_NAME}.tar") != "true" ]; then
  echo "ERROR: backup file ${DP_BACKUP_NAME}.tar not found in the backup repository, cannot restore" >&2
  exit 1
fi

datasafed pull "${DP_BACKUP_NAME}.tar" - | tar -xf - -C $BACKUP_DIR

# Set default values
if [ -z "$jobs" ]; then
  jobs=4
fi

# Resolve source and target database.
# databasePairs is a comma-separated list of source:target pairs. Only the pair
# matching the backed-up database is used; without a matching pair the
# database is restored with its original name.
source_database="$database"
target_database="$database"
if [ -n "${databasePairs:-}" ]; then
  databasePairs="${databasePairs// /}"
  IFS=',' read -ra raw_database_pairs <<< "${databasePairs}"
  for pair in "${raw_database_pairs[@]}"; do
    [ -z "${pair}" ] && continue
    if [[ "${pair}" != *:* ]]; then
      echo "ERROR: invalid databasePairs entry '${pair}', expected source:target" >&2
      exit 1
    fi
    pair_source="${pair%%:*}"
    pair_target="${pair#*:}"
    if [ -z "${pair_source}" ] || [ -z "${pair_target}" ]; then
      echo "ERROR: invalid databasePairs entry '${pair}', expected source:target" >&2
      exit 1
    fi
    if [ "${pair_source}" == "${source_database}" ]; then
      target_database="${pair_target}"
      break
    fi
  done
fi

same_database="false"
if [ "${target_database}" == "${source_database}" ]; then
  same_database="true"
fi

# Build pg_dump parameters
# Roles are not dumped by pg_dump; the target cluster (e.g. a freshly
# restored one) usually does not have the roles referenced by ownership and
# ACL statements, so skip restoring owners and privileges altogether.
# For a same-name restore pg_restore uses -C, which creates the database
# recorded in the archive and ignores -d for data restoration. For a renamed
# database it must connect directly to the target database instead.
if [ "${same_database}" == "true" ]; then
  params="-j $jobs -Fd -v -d postgres --no-owner --no-privileges"
else
  params="-j $jobs -Fd -v -d ${target_database} --no-owner --no-privileges"
fi
if [ -n "$target_database" ]; then
    $psql_cmd -d postgres -Atc "create database $target_database" || echo "Failed to create database $target_database"
fi

# Handle schema selection
if [ -n "$schemas" ]; then
  for schema in $(echo "$schemas" | tr ',' '\n'); do
     params="$params -n $schema"
     if [ -n "$target_database" ]; then
        $psql_cmd -d $target_database -Atc "create schema if not exists $schema" || echo "Failed to create schema $schema"
     fi
  done
fi

# Handle table selection.
# pg_restore's -t matches the archive tag exactly and does not accept a schema
# qualified name (unlike pg_dump's -t, which takes schema-qualified patterns),
# so "schema.table" is translated into "-t table" plus "-n schema". Passing the
# qualified name through would silently match nothing and restore no data.
if [ -n "$tables" ]; then
  schemas_to_create=""
  for table in $(echo "$tables" | tr ',' '\n'); do
     [ -z "$table" ] && continue
     if [ "$table" == "${table#*.}" ]; then
       params="$params -t $table"
     else
       params="$params -t ${table#*.}"
       schemas_to_create="$schemas_to_create"$'\n'"${table%%.*}"
     fi
  done
  params="$params --strict-names"
  for schema in $(echo "$schemas_to_create" | grep -v '^$' | sort -u); do
    # scope the table filter to the schema the table was given with, unless that
    # schema is already selected by the schemas parameter
    if ! echo ",$schemas," | grep -qF ",$schema,"; then
      params="$params -n $schema"
    fi
    if [ -n "$target_database" ]; then
      $psql_cmd -d $target_database -Atc "create schema if not exists $schema" || echo "Failed to create schema $schema"
    fi
  done
fi

# Handle schema only
if [ "$schema_only" == "true" ]; then
  params="$params --schema-only"
fi

if [ "$conflict_policy" == "DROP" ]; then
  params="$params --clean --if-exists"
elif [ "$conflict_policy" == "FAIL" ]; then
  params="$params --exit-on-error"
else
  set +e
fi
if [ "${same_database}" == "true" ]; then
  params="$params -C"
fi

echo "source database: ${source_database}, target database: ${target_database}"
echo "parameters: $params"

# Restore; capture the exit code explicitly instead of letting set -e abort,
# so the conflict policy can decide how ignored errors are reported.
# stderr goes through a synchronous tee (not an async process substitution),
# so /tmp/pg_restore.log is guaranteed complete before it is grepped below.
exec 3>&1
set +e
pg_restore -h ${DP_DB_HOST} -U ${DP_DB_USER} -p ${DP_DB_PORT} ${params} $BACKUP_DIR 2>&1 1>&3 | tee /tmp/pg_restore.log >&2
exit_code=${PIPESTATUS[0]}
set -e
exec 3>&-
# Without --exit-on-error pg_restore continues past per-object errors and
# exits 1 with "errors ignored on restore". Only the non-FAIL policies may
# treat that as success, and only when every error is a benign conflict with
# the existing target database: objects already present ("already exists",
# "multiple primary keys"), or the database in use so its DROP fails. Under
# the default CONTINUE policy (conflict_policy unset or CONTINUE) rows that
# already exist are expected, so duplicate-key COPY errors are tolerated as
# well; the DROP policy keeps failing on them. Missing objects and permission
# problems must always fail.
if [ "$exit_code" -ne 0 ] && [ "$conflict_policy" != "FAIL" ] && [ -f /tmp/pg_restore.log ] \
    && grep -q "pg_restore: warning: errors ignored on restore" /tmp/pg_restore.log; then
  benign_pattern="already exists|multiple primary keys for table|is being accessed by other users"
  if [ "$conflict_policy" != "DROP" ]; then
    benign_pattern="$benign_pattern|duplicate key value violates unique constraint"
  fi
  total_errors=$(grep -c "^pg_restore: error:" /tmp/pg_restore.log || true)
  existing_errors=$(grep "^pg_restore: error:" /tmp/pg_restore.log | grep -cE "$benign_pattern" || true)
  if [ "$total_errors" -gt 0 ] && [ "$total_errors" = "$existing_errors" ]; then
    echo "pg_restore reported only benign conflicts; treating as success under conflict_policy=${conflict_policy:-CONTINUE}"
    exit_code=0
  else
    echo "pg_restore reported non-conflict errors; failing restore" >&2
    grep "^pg_restore: error:" /tmp/pg_restore.log | grep -vE "$benign_pattern" >&2 || true
  fi
fi
exit "$exit_code"
