# shellcheck shell=bash

Describe "InfluxDB cluster export deduplication, schema fidelity, and restore"
  setup() {
    test_dir=$(mktemp -d)
    scripts="${SHELLSPEC_CWD:?}/addons/influxdb/dataprotection"
    mkdir -p "$test_dir/mock_meta" "$test_dir/repo"

    # Default mock cluster state (target initially empty)
    printf '0\n' > "$test_dir/mock_meta/fail_export"
    printf '0\n' > "$test_dir/mock_meta/fail_import"
    printf '0\n' > "$test_dir/mock_meta/fail_push"
    printf '2\n' > "$test_dir/mock_meta/target_nodes"

    # Provide GNU-compatible cp -al wrapper on macOS BSD hosts using hardlinks
    cat > "$test_dir/cp" <<'MOCK'
#!/usr/bin/env bash
set -eu
if [[ "${1:-}" == "-al" ]]; then
  src="${2%/}"
  dst="${3%/}"
  if /bin/cp -al "$src" "$dst" 2>/dev/null; then
    exit 0
  fi
  base=$(basename "$src")
  target_root="$dst/$base"
  mkdir -p "$target_root"
  (
    cd "$src"
    find . -type d | while IFS= read -r d; do
      mkdir -p "$target_root/${d#./}"
    done
    find . -type f | while IFS= read -r f; do
      ln "$src/${f#./}" "$target_root/${f#./}"
    done
  )
  exit 0
fi
exec /bin/cp "$@"
MOCK

    # Stateful mock influx CLI
    cat > "$test_dir/influx" <<'MOCK'
#!/usr/bin/env bash
set -eu
meta_dir="${MOCK_META_DIR:?}"
query=""
database=""
format=""
is_import=0
import_path=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -execute) query="$2"; shift 2 ;;
    -database) database="$2"; shift 2 ;;
    -format) format="$2"; shift 2 ;;
    -import) is_import=1; shift ;;
    -path=*) import_path="${1#-path=}"; shift ;;
    *) shift ;;
  esac
done

if [[ $is_import -eq 1 ]]; then
  fail_mode=$(cat "$meta_dir/fail_import")
  if [[ "$fail_mode" == "1" ]] || [[ "$fail_mode" == "on_db_b" && "$(gzip -dc "$import_path")" == *"CONTEXT-DATABASE:db_b"* ]]; then
    echo "error writing batch: cache-max-memory-size exceeded" >&2
    echo "Failed 5000 inserts"
    exit 0
  fi
  gzip -dc "$import_path" > "$meta_dir/last_imported_content"
  printf '%s\n' "$import_path" >> "$DP_BACKUP_BASE_PATH/imported"
  exit 0
fi

printf '%s\n' "$query" >> "$meta_dir/queries.log"

case "$query" in
  "SHOW SERVERS")
    n=$(cat "$meta_dir/target_nodes")
    echo "name,id,http_addr,tcp_addr"
    if [[ "$n" == "2" ]]; then
      echo "data_nodes,4,influxdb-cluster-data-0.local:8086,influxdb-cluster-data-0.local:8088"
      echo "data_nodes,5,influxdb-cluster-data-1.local:8086,influxdb-cluster-data-1.local:8088"
    else
      for ((idx=1; idx<=n; idx++)); do
        echo "data_nodes,$((idx + 3)),influxdb-cluster-data-$((idx - 1)).local:8086,influxdb-cluster-data-$((idx - 1)).local:8088"
      done
    fi
    ;;
  "SHOW SHARDS")
    cat <<'EOF'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
_internal,8,_internal,monitor,5,2026-11-14T00:00:00Z,2026-11-15T00:00:00Z,2026-11-22T00:00:00Z,4
_internal,9,_internal,monitor,5,2026-11-14T00:00:00Z,2026-11-15T00:00:00Z,2026-11-22T00:00:00Z,5
db_a,27,db_a,autogen,17,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-11-23T00:00:00Z,"5,4"
db_b,28,db_b,rp_30d,18,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-12-16T00:00:00Z,"5,4"
EOF
    ;;
  "SHOW DATABASES")
    echo "name: databases"
    echo "name"
    echo "----"
    echo "_internal"
    if [[ -f "$meta_dir/dbs" ]]; then
      cat "$meta_dir/dbs"
    else
      echo "db_a"
      echo "db_b"
    fi
    ;;
  "SHOW RETENTION POLICIES")
    if [[ -f "$meta_dir/rps_${database}" ]]; then
      cat "$meta_dir/rps_${database}"
    elif [[ "$database" == "db_b" ]]; then
      cat <<'EOF'
name,duration,shardGroupDuration,replicaN,default
autogen,0s,168h0m0s,2,true
rp_30d,720h0m0s,24h0m0s,2,false
EOF
    else
      cat <<'EOF'
name,duration,shardGroupDuration,replicaN,default
autogen,0s,168h0m0s,2,true
EOF
    fi
    ;;
  "CREATE DATABASE "*)
    if [[ "$query" =~ ^CREATE\ DATABASE\ \"([^\"]+)\"\ WITH\ DURATION\ ([^ ]+)\ REPLICATION\ ([0-9]+)((\ SHARD\ DURATION\ )([^ ]+))?\ NAME\ \"([^\"]+)\"$ ]]; then
      db="${BASH_REMATCH[1]}"
      dur="${BASH_REMATCH[2]}"
      rep="${BASH_REMATCH[3]}"
      sdur="${BASH_REMATCH[6]:-168h0m0s}"
      rp="${BASH_REMATCH[7]}"
      echo "$db" >> "$meta_dir/dbs"
      printf 'name,duration,shardGroupDuration,replicaN,default\n%s,%s,%s,%s,true\n' "$rp" "$dur" "$sdur" "$rep" > "$meta_dir/rps_${db}"
    else
      echo "ERR: unexpected CREATE DATABASE syntax: $query" >&2
      exit 1
    fi
    ;;
  "CREATE RETENTION POLICY "*)
    if [[ "$query" =~ ^CREATE\ RETENTION\ POLICY\ \"([^\"]+)\"\ ON\ \"([^\"]+)\"\ DURATION\ ([^ ]+)\ REPLICATION\ ([0-9]+)((\ SHARD\ DURATION\ )([^ ]+))?$ ]]; then
      rp="${BASH_REMATCH[1]}"
      db="${BASH_REMATCH[2]}"
      dur="${BASH_REMATCH[3]}"
      rep="${BASH_REMATCH[4]}"
      sdur="${BASH_REMATCH[7]:-24h0m0s}"
      printf '%s,%s,%s,%s,false\n' "$rp" "$dur" "$sdur" "$rep" >> "$meta_dir/rps_${db}"
    else
      echo "ERR: unexpected CREATE RETENTION POLICY syntax: $query" >&2
      exit 1
    fi
    ;;
  *)
    exit 0
    ;;
esac
MOCK

    # Mock influx_inspect (writes standard header + DDL + DML to stdout '-out -')
    cat > "$test_dir/influx_inspect" <<'MOCK'
#!/usr/bin/env bash
set -eu
meta_dir="${MOCK_META_DIR:?}"
if [[ "$(cat "$meta_dir/fail_export")" == "1" ]]; then
  echo "simulated influx_inspect failure" >&2
  exit 2
fi

out_file=""
data_dir=""
database=""
retention=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -out) out_file="$2"; shift 2 ;;
    -datadir) data_dir="$2"; shift 2 ;;
    -database) database="$2"; shift 2 ;;
    -retention) retention="$2"; shift 2 ;;
    *) shift ;;
  esac
done

rp_label="${retention:-autogen}"
emit_stream() {
  cat <<EOF
# INFLUXDB EXPORT: 1677-09-21T00:12:43Z - 2262-04-11T23:47:16Z
# DDL
CREATE DATABASE "${database}" WITH NAME ${rp_label}
# DML
# CONTEXT-DATABASE:${database}
# CONTEXT-RETENTION-POLICY:${rp_label}
EOF
  if [[ -d "$data_dir/$database" ]] && find "$data_dir/$database" -type f -name "*.tsm" 2>/dev/null | grep -q .; then
    printf 'cpu,host=n1 val=1i 1700000000000000000\n'
  fi
}

if [[ "$out_file" == "-" ]]; then
  emit_stream
else
  mkdir -p "$(dirname "$out_file")"
  emit_stream > "$out_file"
fi
MOCK

    # Mock datasafed
    cat > "$test_dir/datasafed" <<'MOCK'
#!/usr/bin/env bash
set -eu
meta_dir="${MOCK_META_DIR:-}"
case "$1" in
  push)
    if [[ -n "$meta_dir" && -f "$meta_dir/fail_push" && "$(cat "$meta_dir/fail_push")" == "1" ]]; then
      echo "simulated datasafed push failure" >&2
      exit 3
    fi
    dest="$DATASAFED_BACKEND_BASE_PATH/$3"
    mkdir -p "$(dirname "$dest")"
    if [[ -f "$2" ]]; then
      /bin/cp "$2" "$dest"
    else
      cat > "$dest"
    fi
    ;;
  pull)
    src="$DATASAFED_BACKEND_BASE_PATH/${2#/}"
    if [[ $# -ge 3 ]]; then
      mkdir -p "$(dirname "$3")"
      /bin/cp "$src" "$3"
    else
      cat "$src"
    fi
    ;;
  stat)
    printf 'TotalSize: 2048\n'
    ;;
  list)
    find "$DATASAFED_BACKEND_BASE_PATH" -type f | sed "s|^$DATASAFED_BACKEND_BASE_PATH/||" | sort
    ;;
esac
MOCK
    chmod +x "$test_dir/cp" "$test_dir/influx" "$test_dir/influx_inspect" "$test_dir/datasafed"

    # Prepare mock local shard data for both nodes
    data_dir_0="$test_dir/data_node_0"
    data_dir_1="$test_dir/data_node_1"
    mkdir -p "$data_dir_0/data/db_a/autogen/27" "$data_dir_0/wal/db_a/autogen/27"
    mkdir -p "$data_dir_1/data/db_a/autogen/27" "$data_dir_1/wal/db_a/autogen/27"
    mkdir -p "$data_dir_0/data/db_b/rp_30d/28" "$data_dir_0/wal/db_b/rp_30d/28"
    mkdir -p "$data_dir_1/data/db_b/rp_30d/28" "$data_dir_1/wal/db_b/rp_30d/28"
    echo "tsm_data_0" > "$data_dir_0/data/db_a/autogen/27/00001.tsm"
    echo "tsm_data_1" > "$data_dir_1/data/db_a/autogen/27/00001.tsm"
    echo "tsm_data_b0" > "$data_dir_0/data/db_b/rp_30d/28/00001.tsm"
    echo "tsm_data_b1" > "$data_dir_1/data/db_b/rp_30d/28/00001.tsm"
  }

  cleanup() {
    rm -rf "$test_dir"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  It "deduplicates shards, strips DDL streamingly, skips empty replica exports, and writes schema.tsv"
    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-backup.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DATA_DIR="$data_dir_0" DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0" \
      DP_BACKUP_INFO_FILE="$test_dir/info_0" \
      DP_TARGET_POD_NAME="influxdb-cluster-data-0" \
      bash

    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-backup.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DATA_DIR="$data_dir_1" DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-1" \
      DP_BACKUP_INFO_FILE="$test_dir/info_1" \
      DP_TARGET_POD_NAME="influxdb-cluster-data-1" \
      bash

    # Node 0 exports pure-DML archive starting with '# DML'
    node0_out="$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    The file "$node0_out" should be exist
    The line 1 of contents of file <(gzip -dc "$node0_out") should eq "# DML"
    The contents of file <(gzip -dc "$node0_out") should include "# CONTEXT-DATABASE:db_a"
    The contents of file <(gzip -dc "$node0_out") should not include "# DDL"
    The contents of file <(gzip -dc "$node0_out") should not include "CREATE DATABASE"

    # Both nodes upload schema.tsv with real RP metadata
    The file "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" should be exist
    The contents of file "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" should include "$(printf 'db_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse')"

    # Node 1 owns no primary shards so skips db_a/db.lp.gz and uploads export_empty.lp.gz
    The file "$test_dir/repo/influxdb-cluster-data-1/db_a/db.lp.gz" should not be exist
    The file "$test_dir/repo/influxdb-cluster-data-1/export_empty.lp.gz" should be exist

    # Staging directories cleaned up
    staging_0=$(find "$data_dir_0" -maxdepth 1 -name ".stage_export_*" 2>/dev/null)
    staging_1=$(find "$data_dir_1" -maxdepth 1 -name ".stage_export_*" 2>/dev/null)
    The variable staging_0 should be blank
    The variable staging_1 should be blank
  End

  It "propagates influx_inspect failure through export pipe"
    printf '1\n' > "$test_dir/mock_meta/fail_export"
    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-backup.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DATA_DIR='$data_dir_0' DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_BACKUP_INFO_FILE='$test_dir/info_0' \
      DP_TARGET_POD_NAME='influxdb-cluster-data-0' \
      bash"
    The status should be failure
    The output should include "Checking cluster shard distribution"
    The stderr should include "simulated influx_inspect failure"
    The file "$test_dir/info_0.exit" should be exist
  End

  It "propagates datasafed push failure during streaming backup"
    printf '1\n' > "$test_dir/mock_meta/fail_push"
    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-backup.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DATA_DIR='$data_dir_0' DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_BACKUP_INFO_FILE='$test_dir/info_0' \
      DP_TARGET_POD_NAME='influxdb-cluster-data-0' \
      bash"
    The status should be failure
    The output should include "Streaming export to"
    The stderr should include "simulated datasafed push failure"
    The file "$test_dir/info_0.exit" should be exist
  End

  It "pre-creates schema (default RP first, then secondary RPs) and clamps replicaN to target nodeN"
    # Prepare multi-pod backup with replicaN=3 while target has only 2 data_nodes
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d" "$test_dir/repo/influxdb-cluster-data-1/db_b"
    printf 'db_b\tautogen\t0s\t168h0m0s\t3\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t3\tfalse\n' \
      > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    cp "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" "$test_dir/repo/influxdb-cluster-data-1/db_b/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_30d\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz"

    # Empty target databases initially
    : > "$test_dir/mock_meta/dbs"

    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-restore.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0" \
      DP_TARGET_RELATIVE_PATH="influxdb-cluster-data-0" \
      selection='"db_b"/"rp_30d"' \
      bash 2>"$test_dir/restore.err"

    # Clamped replicaN=2 (not 3), created default RP autogen first, then rp_30d
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_b" WITH DURATION 0s REPLICATION 2 SHARD DURATION 168h0m0s NAME "autogen"'
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE RETENTION POLICY "rp_30d" ON "db_b" DURATION 720h0m0s REPLICATION 2 SHARD DURATION 24h0m0s'
    The contents of file "$test_dir/restore.err" should include "Clamping replication factor for db_b.rp_30d from 3 to target node count 2"
    The contents of file "$test_dir/repo/influxdb-cluster-data-0/imported" should include "/downloads/0.lp.gz"
    The line 1 of contents of file "$test_dir/mock_meta/last_imported_content" should eq "# DML"
  End

  It "skips importing when target retention policy already exists under default idempotency_policy=skip"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d"
    printf 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' \
      > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_30d\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz"

    # Target already has db_b with rp_30d (even with different specs); default skip ignores spec diff and skips import
    printf 'db_b\n' > "$test_dir/mock_meta/dbs"
    cat <<'EOF' > "$test_dir/mock_meta/rps_db_b"
name,duration,shardGroupDuration,replicaN,default
autogen,0s,168h0m0s,2,true
rp_30d,24h0m0s,24h0m0s,1,false
EOF

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be success
    The output should include "skipping import (idempotency_policy=skip)"
    The output should include "SKIPPED_COUNT=1"
    The output should include "=== RESTORE SUMMARY (STATUS=COMPLETED) ==="
    The file "$test_dir/repo/influxdb-cluster-data-0/imported" should not be exist
  End

  It "fails loudly when influx -import reports Failed inserts even with zero exit"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    : > "$test_dir/mock_meta/dbs"
    printf '1\n' > "$test_dir/mock_meta/fail_import"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be failure
    The output should include "Failed 5000 inserts"
    The stderr should include "ERROR: Import failed"
  End

  It "fails fast when schema.tsv metadata is missing"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf '# DML\ncpu val=1i 1700000000000000000\n' | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be failure
    The output should include "Starting InfluxDB cluster restore"
    The stderr should include "No schema.tsv metadata found in backup"
  End

  It "prints structured succeeded, failed, and pending summary on partial import failure"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a" \
             "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d" \
             "$test_dir/repo/influxdb-cluster-data-0/db_c"
    printf 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    printf 'db_c\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_c/schema.tsv"

    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_30d\ncpu val=2i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz"
    printf '# DML\n# CONTEXT-DATABASE:db_c\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=3i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_c/db.lp.gz"

    : > "$test_dir/mock_meta/dbs"
    printf 'on_db_b\n' > "$test_dir/mock_meta/fail_import"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be failure
    The output should include "Failed 5000 inserts"
    The stderr should include "=== RESTORE SUMMARY (STATUS=FAILED) ==="
    The stderr should include "SUCCEEDED_COUNT=1 FAILED_COUNT=1 PENDING_COUNT=1"
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_a/db.lp.gz [db="db_a"]'
    The stderr should include 'FAILED: influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz [db="db_b" rp="rp_30d"]'
    The stderr should include 'PENDING: influxdb-cluster-data-0/db_c/db.lp.gz [db="db_c"]'
    The stderr should include 'RETRY_SELECTION="db_b"/"rp_30d","db_c"'
  End

  It "re-imports data into existing retention policies when idempotency_policy is import"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d"
    printf 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' \
      > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_30d\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz"

    printf 'db_b\n' > "$test_dir/mock_meta/dbs"
    cat <<'EOF' > "$test_dir/mock_meta/rps_db_b"
name,duration,shardGroupDuration,replicaN,default
autogen,0s,168h0m0s,2,true
rp_30d,24h0m0s,24h0m0s,1,false
EOF

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      idempotency_policy=import \
      bash"
    The status should be success
    The output should include "re-importing data (idempotency_policy=import)"
    The output should include "=== RESTORE SUMMARY (STATUS=COMPLETED) ==="
    The file "$test_dir/repo/influxdb-cluster-data-0/imported" should be exist
  End

  It "rejects unsupported idempotency_policy values"
    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      idempotency_policy=replace \
      bash"
    The status should be failure
    The output should include "Starting InfluxDB cluster restore"
    The stderr should include "Invalid idempotency_policy value"
  End

  It "continues importing remaining databases when continue_on_error is true"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a" \
             "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d" \
             "$test_dir/repo/influxdb-cluster-data-0/db_c"
    printf 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    printf 'db_c\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_c/schema.tsv"

    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_30d\ncpu val=2i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz"
    printf '# DML\n# CONTEXT-DATABASE:db_c\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=3i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_c/db.lp.gz"

    : > "$test_dir/mock_meta/dbs"
    printf 'on_db_b\n' > "$test_dir/mock_meta/fail_import"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      continue_on_error=true \
      bash"
    The status should be failure
    The output should include "Failed 5000 inserts"
    The stderr should include "SUCCEEDED_COUNT=2 FAILED_COUNT=1 PENDING_COUNT=0"
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_a/db.lp.gz [db="db_a"]'
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_c/db.lp.gz [db="db_c"]'
    The stderr should include 'FAILED: influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz [db="db_b" rp="rp_30d"]'
    The stderr should include 'RETRY_SELECTION="db_b"/"rp_30d"'
  End

  It "overrides replication factor when replication parameter is set"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      replication=1 \
      bash"
    The status should be success
    The output should include "replication=1"
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_a" WITH DURATION 0s REPLICATION 1 SHARD DURATION 168h0m0s NAME "autogen"'
  End

  It "matches SHOW SERVERS host prefix on exact boundary without colliding with data-10"
    cat > "$test_dir/influx" <<'MOCK_PREFIX_INFLUX'
#!/usr/bin/env bash
query=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -execute) query="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "$query" >> "$MOCK_META_DIR/queries.log"
case "$query" in
  "SHOW SERVERS")
    cat <<'CSV'
name,id,http_addr,tcp_addr
data_nodes,4,influxdb-cluster-data-10.local:8086,influxdb-cluster-data-10.local:8088
data_nodes,5,influxdb-cluster-data-1.local:8086,influxdb-cluster-data-1.local:8088
CSV
    ;;
  "SHOW DATABASES")
    printf 'name: databases\nname\n----\ndb_a\n'
    ;;
  "SHOW RETENTION POLICIES"*)
    printf 'name,duration,shardGroupDuration,replicaN,default\nautogen,0s,168h0m0s,1,true\n'
    ;;
  "SHOW SHARDS")
    cat <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
db_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4
db_a,102,db_a,autogen,2,2026-01-08T00:00:00Z,2026-01-15T00:00:00Z,2026-01-15T00:00:00Z,5
CSV
    ;;
  *) exit 1 ;;
esac
MOCK_PREFIX_INFLUX
    chmod +x "$test_dir/influx"

    cat > "$test_dir/influx_inspect" <<'MOCK_PREFIX_INSPECT'
#!/usr/bin/env bash
data_dir=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -datadir) data_dir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
ls "$data_dir/db_a/autogen" > "$MOCK_META_DIR/staged_shards.log"
cat <<'LP'
# DML
# CONTEXT-DATABASE:db_a
# CONTEXT-RETENTION-POLICY:autogen
cpu val=1i 1700000000000000000
LP
MOCK_PREFIX_INSPECT
    chmod +x "$test_dir/influx_inspect"

    mkdir -p "$test_dir/influxdb/data/db_a/autogen/101" "$test_dir/influxdb/data/db_a/autogen/102"
    mkdir -p "$test_dir/influxdb/wal/db_a/autogen/101" "$test_dir/influxdb/wal/db_a/autogen/102"
    echo "tsm101" > "$test_dir/influxdb/data/db_a/autogen/101/00001.tsm"
    echo "tsm102" > "$test_dir/influxdb/data/db_a/autogen/102/00001.tsm"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-backup.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DATA_DIR='$test_dir/influxdb' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-1' \
      DP_TARGET_POD_NAME='influxdb-cluster-data-1' \
      DP_BACKUP_INFO_FILE='$test_dir/backup.info' \
      bash"
    The status should be success
    The output should include "Deduplication active (Node ID: 5, Pod: influxdb-cluster-data-1). Primary shards assigned to this node: 1"
    The contents of file "$test_dir/mock_meta/staged_shards.log" should include "102"
    The contents of file "$test_dir/mock_meta/staged_shards.log" should not include "101"
  End

  It "skips restore cleanly when target pod ordinal in POD_FQDN_LIST is non-zero"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      POD_FQDN_LIST='cress-influxdb-data-0.cress-influxdb-data-headless.ns.svc.cluster.local,cress-influxdb-data-1.cress-influxdb-data-headless.ns.svc.cluster.local' \
      DP_DB_HOST='cress-influxdb-data-1.cress-influxdb-data-headless' DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be success
    The output should include "Target pod cress-influxdb-data-1 has ordinal 1 in POD_FQDN_LIST (non-zero); skipping cluster restore."
    The path "$test_dir/mock_meta/queries.log" should not be exist
  End

  It "executes restore when target pod matches first entry in POD_FQDN_LIST"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf 'db_a\tautogen\t0s\t168h0m0s\t1\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      POD_FQDN_LIST='cress-influxdb-data-2.cress-influxdb-data-headless.ns.svc.cluster.local,cress-influxdb-data-3.cress-influxdb-data-headless.ns.svc.cluster.local' \
      DP_DB_HOST='cress-influxdb-data-2.cress-influxdb-data-headless' DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be success
    The output should include "Starting InfluxDB cluster restore (import)"
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_a"'
  End

  It "passes duration parameter directly through to InfluxDB DDL for all restored RPs"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_7d"
    printf 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_7d\t168h0m0s\t24h0m0s\t2\tfalse\n' \
      > "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_b\n# CONTEXT-RETENTION-POLICY:rp_7d\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_b/rp/rp_7d/data.lp.gz"
    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      duration=30d \
      bash"
    The status should be success
    The output should include "duration=30d"
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_b" WITH DURATION 30d REPLICATION 2 SHARD DURATION 168h0m0s NAME "autogen"'
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE RETENTION POLICY "rp_7d" ON "db_b" DURATION 30d REPLICATION 2 SHARD DURATION 24h0m0s'
  End

  It "passes duration=INF directly through to InfluxDB DDL"
    mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
    printf 'db_a\tautogen\t168h0m0s\t24h0m0s\t1\ttrue\n' > "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv"
    printf '# DML\n# CONTEXT-DATABASE:db_a\n# CONTEXT-RETENTION-POLICY:autogen\ncpu val=1i 1700000000000000000\n' \
      | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      duration=INF \
      bash"
    The status should be success
    The output should include "duration=INF"
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_a" WITH DURATION INF REPLICATION 1 SHARD DURATION 24h0m0s NAME "autogen"'
  End

  It "rejects duration values with whitespace or statement separators"
    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      duration='30d;DROP' \
      bash"
    The status should be failure
    The output should include "Starting InfluxDB cluster restore (import)"
    The stderr should include "Invalid duration value"
  End

  It "passes -ssl -unsafeSsl to influx CLI in cluster backup and restore when TLS_ENABLED=true"
    cat > "$test_dir/influx" <<'MOCK_TLS_INFLUX'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_META_DIR/influx_args.log"
has_ssl=0
has_unsafe=0
query=""
import_mode=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -ssl) has_ssl=1; shift ;;
    -unsafeSsl) has_unsafe=1; shift ;;
    -execute) query="$2"; shift 2 ;;
    -import) import_mode=1; shift ;;
    *) shift ;;
  esac
done
if [[ "$has_ssl" -ne 1 || "$has_unsafe" -ne 1 ]]; then
  echo "Client sent an HTTP request to an HTTPS server" >&2
  exit 1
fi
if [[ "$import_mode" -eq 1 ]]; then
  exit 0
fi
case "$query" in
  "SHOW SERVERS")
    printf 'name,id,http_addr,tcp_addr\ndata_nodes,4,influxdb-cluster-data-0.local:8086,influxdb-cluster-data-0.local:8088\n'
    ;;
  "SHOW DATABASES")
    if [[ -f "$MOCK_META_DIR/dbs" ]]; then
      printf 'name: databases\nname\n----\n%s\n' "$(cat "$MOCK_META_DIR/dbs")"
    else
      printf 'name: databases\nname\n----\ndb_a\n'
    fi
    ;;
  "SHOW RETENTION POLICIES"*)
    printf 'name,duration,shardGroupDuration,replicaN,default\nautogen,0s,168h0m0s,1,true\n'
    ;;
  "SHOW SHARDS")
    printf 'name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners\ndb_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4\n'
    ;;
  CREATE*)
    printf 'db_a\n' > "$MOCK_META_DIR/dbs"
    ;;
  *) exit 1 ;;
esac
MOCK_TLS_INFLUX
    chmod +x "$test_dir/influx"

    mkdir -p "$data_dir_0/data/db_a/autogen/101" "$data_dir_0/wal/db_a/autogen/101"
    echo "tsm_tls" > "$data_dir_0/data/db_a/autogen/101/00001.tsm"

    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-backup.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DATA_DIR="$data_dir_0" DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      TLS_ENABLED=true \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0" \
      DP_TARGET_POD_NAME="influxdb-cluster-data-0" \
      DP_BACKUP_INFO_FILE="$test_dir/backup_tls.info" \
      bash >/dev/null

    : > "$test_dir/mock_meta/dbs"

    When run bash -c "cat '$scripts/cluster-common.sh' '$scripts/selection.sh' '$scripts/cluster-restore.sh' | env \
      PATH='$test_dir:$PATH' DP_DATASAFED_BIN_PATH='$test_dir' MOCK_META_DIR='$test_dir/mock_meta' \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      TLS_ENABLED=true \
      DP_BACKUP_BASE_PATH='$test_dir/repo/influxdb-cluster-data-0' \
      DP_TARGET_RELATIVE_PATH='influxdb-cluster-data-0' \
      bash"
    The status should be success
    The output should include "InfluxDB cluster import and schema verification completed successfully."
    The contents of file "$test_dir/mock_meta/influx_args.log" should include "-ssl -unsafeSsl"
  End
End
