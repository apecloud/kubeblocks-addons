# shellcheck shell=bash

Describe "InfluxDB cluster export deduplication, schema fidelity, and restore"
  setup_cluster_spec() {
    test_dir=$(mktemp -d)
    scripts="${SHELLSPEC_CWD:?}/addons/influxdb/dataprotection"
    mkdir -p "$test_dir/mock_meta" "$test_dir/repo"

    # Default mock cluster state (config-driven via $MOCK_META_DIR)
    printf '0\n' > "$test_dir/mock_meta/fail_export"
    printf '0\n' > "$test_dir/mock_meta/fail_import"
    printf '0\n' > "$test_dir/mock_meta/fail_push"
    printf '0\n' > "$test_dir/mock_meta/fail_rp_query"
    printf '0\n' > "$test_dir/mock_meta/require_tls"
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

    # Unified configuration-driven mock influx CLI
    cat > "$test_dir/influx" <<'MOCK'
#!/usr/bin/env bash
set -eu
meta_dir="${MOCK_META_DIR:?}"
printf '%s\n' "$*" >> "$meta_dir/influx_args.log"

query=""
database=""
is_import=0
import_path=""
has_ssl=0
has_unsafe=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -ssl) has_ssl=1; shift ;;
    -unsafeSsl) has_unsafe=1; shift ;;
    -execute) query="$2"; shift 2 ;;
    -database) database="$2"; shift 2 ;;
    -format) shift 2 ;;
    -import) is_import=1; shift ;;
    -path=*) import_path="${1#-path=}"; shift ;;
    *) shift ;;
  esac
done

if [[ -f "$meta_dir/require_tls" && "$(cat "$meta_dir/require_tls")" == "1" ]]; then
  if [[ "$has_ssl" -ne 1 || "$has_unsafe" -ne 1 ]]; then
    echo "Client sent an HTTP request to an HTTPS server" >&2
    exit 1
  fi
fi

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
    if [[ -f "$meta_dir/servers_csv" ]]; then
      cat "$meta_dir/servers_csv"
    else
      n=$(cat "$meta_dir/target_nodes")
      echo "name,id,http_addr,tcp_addr"
      for ((idx=1; idx<=n; idx++)); do
        echo "data_nodes,$((idx + 3)),influxdb-cluster-data-$((idx - 1)).local:8086,influxdb-cluster-data-$((idx - 1)).local:8088"
      done
    fi
    ;;
  "SHOW SHARDS")
    if [[ -f "$meta_dir/shards_csv" ]]; then
      cat "$meta_dir/shards_csv"
    else
      cat <<'EOF'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
_internal,8,_internal,monitor,5,2026-11-14T00:00:00Z,2026-11-15T00:00:00Z,2026-11-22T00:00:00Z,4
_internal,9,_internal,monitor,5,2026-11-14T00:00:00Z,2026-11-15T00:00:00Z,2026-11-22T00:00:00Z,5
db_a,27,db_a,autogen,17,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-11-23T00:00:00Z,"5,4"
db_b,28,db_b,rp_30d,18,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-12-16T00:00:00Z,"5,4"
EOF
    fi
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
    rp_rc=$(cat "$meta_dir/fail_rp_query" 2>/dev/null || echo 0)
    if [[ "$rp_rc" != "0" ]]; then
      exit "$rp_rc"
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

if [[ -d "$data_dir/$database" ]]; then
  find "$data_dir/$database" -mindepth 2 -maxdepth 2 -type d -exec basename {} \; >> "$meta_dir/staged_shards.log"
fi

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
  if [[ -n "$retention" && -d "$data_dir/$database/$retention" ]]; then
    while IFS= read -r tsm_file; do
      [[ -n "$tsm_file" ]] || continue
      shard_id=$(basename "$(dirname "$tsm_file")")
      tsm_val=$(tr -d '\r\n' < "$tsm_file")
      printf 'cpu,shard=%s,val=%s val=1i 1700000000000000000\n' "$shard_id" "$tsm_val"
    done < <(find "$data_dir/$database/$retention" -type f -name "*.tsm" 2>/dev/null | sort)
  elif [[ -z "$retention" && -d "$data_dir/$database" ]]; then
    while IFS= read -r tsm_file; do
      [[ -n "$tsm_file" ]] || continue
      shard_id=$(basename "$(dirname "$tsm_file")")
      tsm_val=$(tr -d '\r\n' < "$tsm_file")
      printf 'cpu,shard=%s,val=%s val=1i 1700000000000000000\n' "$shard_id" "$tsm_val"
    done < <(find "$data_dir/$database" -type f -name "*.tsm" 2>/dev/null | sort)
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

    data_dir_0="$test_dir/data_node_0"
    data_dir_1="$test_dir/data_node_1"
    seed_local_shards "$data_dir_0" db_a autogen 27 tsm_data_0
    seed_local_shards "$data_dir_1" db_a autogen 27 tsm_data_1
    seed_local_shards "$data_dir_0" db_b rp_30d 28 tsm_data_b0
    seed_local_shards "$data_dir_1" db_b rp_30d 28 tsm_data_b1
  }

  teardown_cluster_spec() {
    rm -rf "$test_dir"
  }

  # Executors
  run_cluster_backup() {
    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-backup.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DATA_DIR="$data_dir_0" DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0" \
      DP_BACKUP_INFO_FILE="$test_dir/info_0" \
      DP_TARGET_POD_NAME="influxdb-cluster-data-0" \
      "$@" bash
  }

  run_cluster_restore() {
    cat "$scripts/cluster-common.sh" "$scripts/selection.sh" "$scripts/cluster-restore.sh" | env \
      PATH="$test_dir:$PATH" DP_DATASAFED_BIN_PATH="$test_dir" MOCK_META_DIR="$test_dir/mock_meta" \
      DP_DB_HOST=127.0.0.1 DP_DB_PASSWORD=pwd \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0" \
      DP_TARGET_RELATIVE_PATH="influxdb-cluster-data-0" \
      "$@" bash
  }

  # Fixture helpers
  seed_local_shards() {
    local base_dir=$1 db=$2 rp=$3 shard_id=$4 content=${5:-tsm_data}
    mkdir -p "$base_dir/data/$db/$rp/$shard_id" "$base_dir/wal/$db/$rp/$shard_id"
    printf '%s\n' "$content" > "$base_dir/data/$db/$rp/$shard_id/00001.tsm"
  }

  seed_target_rps() {
    local db=$1
    shift
    touch "$test_dir/mock_meta/dbs"
    grep -qxF "$db" "$test_dir/mock_meta/dbs" 2>/dev/null || printf '%s\n' "$db" >> "$test_dir/mock_meta/dbs"
    printf 'name,duration,shardGroupDuration,replicaN,default\n' > "$test_dir/mock_meta/rps_${db}"
    printf '%s\n' "$@" >> "$test_dir/mock_meta/rps_${db}"
  }

  seed_backup_archive() {
    local pod_dir=$1 db=$2 rp=$3 schema_rows=$4 val=${5:-1i}
    local rp_ctx="${rp:-autogen}" archive_file
    mkdir -p "$test_dir/repo/$pod_dir/$db"
    printf '%b' "$schema_rows" > "$test_dir/repo/$pod_dir/$db/schema.tsv"
    if [[ -n "$rp" ]]; then
      mkdir -p "$test_dir/repo/$pod_dir/$db/rp/$rp"
      archive_file="$test_dir/repo/$pod_dir/$db/rp/$rp/data.lp.gz"
    else
      archive_file="$test_dir/repo/$pod_dir/$db/db.lp.gz"
    fi
    printf '# DML\n# CONTEXT-DATABASE:%s\n# CONTEXT-RETENTION-POLICY:%s\ncpu val=%s 1700000000000000000\n' \
      "$db" "$rp_ctx" "$val" | gzip > "$archive_file"
  }

  BeforeEach 'setup_cluster_spec'
  AfterEach 'teardown_cluster_spec'

  It "deduplicates shards, strips DDL streamingly, skips empty replica exports, and writes schema.tsv"
    cat > "$test_dir/mock_meta/shards_csv" <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
_internal,8,_internal,monitor,5,2026-11-14T00:00:00Z,2026-11-15T00:00:00Z,2026-11-22T00:00:00Z,4
db_a,101,db_a,autogen,17,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-11-23T00:00:00Z,"4,5"
db_a,102,db_a,autogen,18,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-11-23T00:00:00Z,5
db_b,28,db_b,rp_30d,19,2026-11-16T00:00:00Z,2026-11-23T00:00:00Z,2026-12-16T00:00:00Z,"4,5"
CSV
    rm -rf "$data_dir_0/data" "$data_dir_0/wal" "$data_dir_1/data" "$data_dir_1/wal"
    seed_local_shards "$data_dir_0" db_a autogen 101 tsm101
    seed_local_shards "$data_dir_0" db_a autogen 102 tsm102
    seed_local_shards "$data_dir_0" db_b rp_30d 28 tsm28
    seed_local_shards "$data_dir_1" db_a autogen 101 tsm101
    seed_local_shards "$data_dir_1" db_a autogen 102 tsm102
    seed_local_shards "$data_dir_1" db_b rp_30d 28 tsm28

    run_cluster_backup
    run_cluster_backup DATA_DIR="$data_dir_1" \
      DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-1" \
      DP_BACKUP_INFO_FILE="$test_dir/info_1" \
      DP_TARGET_POD_NAME="influxdb-cluster-data-1"

    node0_out="$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"
    node1_out="$test_dir/repo/influxdb-cluster-data-1/db_a/db.lp.gz"
    The file "$node0_out" should be exist
    The file "$node1_out" should be exist
    The line 1 of contents of file <(gzip -dc "$node0_out") should eq "# DML"
    The contents of file <(gzip -dc "$node0_out") should include "shard=101,val=tsm101"
    The contents of file <(gzip -dc "$node0_out") should not include "tsm102"
    The contents of file <(gzip -dc "$node0_out") should not include "# DDL"
    The contents of file <(gzip -dc "$node0_out") should not include "CREATE DATABASE"

    The contents of file <(gzip -dc "$node1_out") should include "shard=102,val=tsm102"
    The contents of file <(gzip -dc "$node1_out") should not include "tsm101"

    The file "$test_dir/repo/influxdb-cluster-data-0/db_b/db.lp.gz" should be exist
    The contents of file <(gzip -dc "$test_dir/repo/influxdb-cluster-data-0/db_b/db.lp.gz") should include "shard=28,val=tsm28"
    The file "$test_dir/repo/influxdb-cluster-data-1/db_b/db.lp.gz" should not be exist

    The file "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" should be exist
    The contents of file "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" should include "$(printf 'db_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse')"

    staging_0=$(find "$data_dir_0" -maxdepth 1 -name ".stage_export_*" 2>/dev/null)
    staging_1=$(find "$data_dir_1" -maxdepth 1 -name ".stage_export_*" 2>/dev/null)
    The variable staging_0 should be blank
    The variable staging_1 should be blank
  End

  It "fails backup without uploading artifacts or schema when SHOW RETENTION POLICIES exits non-zero"
    printf '7\n' > "$test_dir/mock_meta/fail_rp_query"

    When run run_cluster_backup
    The status should be failure
    The output should include "Checking cluster shard distribution"
    The stderr should include "Failed to query retention policies"
    The path "$test_dir/repo/influxdb-cluster-data-0/db_a/schema.tsv" should not be exist
    The path "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz" should not be exist
    The file "$test_dir/info_0.exit" should be exist
  End

  It "propagates influx_inspect failure through export pipe"
    printf '1\n' > "$test_dir/mock_meta/fail_export"
    When run run_cluster_backup
    The status should be failure
    The output should include "Checking cluster shard distribution"
    The stderr should include "simulated influx_inspect failure"
    The file "$test_dir/info_0.exit" should be exist
  End

  It "propagates datasafed push failure during streaming backup"
    printf '1\n' > "$test_dir/mock_meta/fail_push"
    When run run_cluster_backup
    The status should be failure
    The output should include "Streaming export to"
    The stderr should include "simulated datasafed push failure"
    The file "$test_dir/info_0.exit" should be exist
  End

  It "pre-creates schema (default RP first, then secondary RPs) and clamps replicaN to target nodeN"
    seed_backup_archive influxdb-cluster-data-0 db_b rp_30d 'db_b\tautogen\t0s\t168h0m0s\t3\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t3\tfalse\n'
    mkdir -p "$test_dir/repo/influxdb-cluster-data-1/db_b"
    cp "$test_dir/repo/influxdb-cluster-data-0/db_b/schema.tsv" "$test_dir/repo/influxdb-cluster-data-1/db_b/schema.tsv"
    : > "$test_dir/mock_meta/dbs"

    run_cluster_restore selection='"db_b"/"rp_30d"' 2>"$test_dir/restore.err"

    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_b" WITH DURATION 0s REPLICATION 2 SHARD DURATION 168h0m0s NAME "autogen"'
    The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE RETENTION POLICY "rp_30d" ON "db_b" DURATION 720h0m0s REPLICATION 2 SHARD DURATION 24h0m0s'
    The contents of file "$test_dir/restore.err" should include "Clamping replication factor for db_b.rp_30d from 3 to target node count 2"
    The contents of file "$test_dir/repo/influxdb-cluster-data-0/imported" should include "/downloads/0.lp.gz"
    The line 1 of contents of file "$test_dir/mock_meta/last_imported_content" should eq "# DML"
  End

  It "prints structured succeeded, failed, and pending summary on partial import failure"
    seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' 1i
    seed_backup_archive influxdb-cluster-data-0 db_b rp_30d 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' 2i
    seed_backup_archive influxdb-cluster-data-0 db_c "" 'db_c\tautogen\t0s\t168h0m0s\t2\ttrue\n' 3i
    : > "$test_dir/mock_meta/dbs"
    printf 'on_db_b\n' > "$test_dir/mock_meta/fail_import"

    When run run_cluster_restore
    The status should be failure
    The output should include "Failed 5000 inserts"
    The stderr should include "=== RESTORE SUMMARY (STATUS=FAILED) ==="
    The stderr should include "SUCCEEDED_COUNT=1 FAILED_COUNT=1 PENDING_COUNT=1"
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_a/db.lp.gz [db="db_a"]'
    The stderr should include 'FAILED: influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz [db="db_b" rp="rp_30d"]'
    The stderr should include 'PENDING: influxdb-cluster-data-0/db_c/db.lp.gz [db="db_c"]'
    The stderr should include $'\nRETRY_SELECTION="db_b"/"rp_30d","db_c"\n'
  End

  It "continues importing remaining databases when continue_on_error is true"
    seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n' 1i
    seed_backup_archive influxdb-cluster-data-0 db_b rp_30d 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n' 2i
    seed_backup_archive influxdb-cluster-data-0 db_c "" 'db_c\tautogen\t0s\t168h0m0s\t2\ttrue\n' 3i
    : > "$test_dir/mock_meta/dbs"
    printf 'on_db_b\n' > "$test_dir/mock_meta/fail_import"

    When run run_cluster_restore continue_on_error=true
    The status should be failure
    The output should include "Failed 5000 inserts"
    The stderr should include "SUCCEEDED_COUNT=2 FAILED_COUNT=1 PENDING_COUNT=0"
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_a/db.lp.gz [db="db_a"]'
    The stderr should include 'SUCCEEDED: influxdb-cluster-data-0/db_c/db.lp.gz [db="db_c"]'
    The stderr should include 'FAILED: influxdb-cluster-data-0/db_b/rp/rp_30d/data.lp.gz [db="db_b" rp="rp_30d"]'
    The stderr should include $'\nRETRY_SELECTION="db_b"/"rp_30d"\n'
  End

  It "skips restore cleanly when target pod ordinal in POD_FQDN_LIST is non-zero"
    seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n'
    : > "$test_dir/mock_meta/dbs"

    When run run_cluster_restore \
      POD_FQDN_LIST='cress-influxdb-data-0.cress-influxdb-data-headless.ns.svc.cluster.local,cress-influxdb-data-1.cress-influxdb-data-headless.ns.svc.cluster.local' \
      DP_DB_HOST='cress-influxdb-data-1.cress-influxdb-data-headless'
    The status should be success
    The output should include "Target pod cress-influxdb-data-1 has ordinal 1 in POD_FQDN_LIST (non-zero); skipping cluster restore."
    The path "$test_dir/mock_meta/queries.log" should not be exist
  End

  It "passes -ssl -unsafeSsl to influx CLI in cluster backup and restore when TLS_ENABLED=true"
    printf '1\n' > "$test_dir/mock_meta/require_tls"
    printf '1\n' > "$test_dir/mock_meta/target_nodes"
    cat > "$test_dir/mock_meta/shards_csv" <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
db_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4
CSV
    printf 'db_a\n' > "$test_dir/mock_meta/dbs"
    seed_target_rps db_a "autogen,0s,168h0m0s,1,true"
    seed_local_shards "$data_dir_0" db_a autogen 101 tsm_tls

    run_cluster_backup TLS_ENABLED=true >/dev/null
    : > "$test_dir/mock_meta/dbs"

    When run run_cluster_restore TLS_ENABLED=true
    The status should be success
    The output should include "InfluxDB cluster import and schema verification completed successfully."
    The contents of file "$test_dir/mock_meta/influx_args.log" should include "-ssl -unsafeSsl"
    The contents of file "$test_dir/repo/influxdb-cluster-data-0/imported" should include "/downloads/0.lp.gz"
    The contents of file "$test_dir/mock_meta/last_imported_content" should include "shard=101,val=tsm_tls"
    The contents of file "$test_dir/mock_meta/last_imported_content" should not include "tsm_data_0"
  End

  Context "Function-level unit tests (When call)"
    init_ut_env() {
      export PATH="$test_dir:/usr/bin:/bin:/usr/sbin:/sbin"
      export MOCK_META_DIR="$test_dir/mock_meta"
      export DP_DB_HOST="127.0.0.1"
      export DP_DB_PORT="8086"
      export DP_DB_USER="admin"
      export INFLUX_HOST="127.0.0.1"
      export INFLUX_PORT="8086"
      export INFLUX_USER="admin"
      export INFLUX_PASSWORD="secret"
      export DP_BACKUP_BASE_PATH="$test_dir/repo/influxdb-cluster-data-0"
      export DATASAFED_BACKEND_BASE_PATH="$DP_BACKUP_BASE_PATH"
      export DP_BACKUP_INFO_FILE="$test_dir/backup_info.json"
      work_dir="$test_dir/ut_work"
      export_dir="${work_dir}/exports"
      uploaded_dir="${work_dir}/uploaded"
      assigned_shards_file="${work_dir}/assigned_shards.txt"
      mkdir -p "$export_dir" "$uploaded_dir" "$DP_BACKUP_BASE_PATH"
    }

    Context "cluster-common.sh functions"
      It "allows sourcing cluster-common.sh without env vars and resolves pod ordinal"
        unset DP_DB_HOST DP_DB_PASSWORD DP_BACKUP_BASE_PATH
        # shellcheck source=/dev/null
        source "$scripts/cluster-common.sh"
        export POD_FQDN_LIST="cress-influxdb-data-0.headless.svc,cress-influxdb-data-1.headless.svc"

        When call get_pod_ordinal "cress-influxdb-data-1"
        The status should be success
        The output should equal "1"
      End

      It "escapes backslashes and double quotes in quote_influx_ident"
        # shellcheck source=/dev/null
        source "$scripts/cluster-common.sh"

        When call quote_influx_ident 'db"name\x'
        The status should be success
        The output should equal '"db\"name\\x"'
      End
    End

    Context "cluster-backup.sh functions"
      load_backup_script() {
        init_ut_env
        # shellcheck source=/dev/null
        source "$scripts/cluster-common.sh"
        # shellcheck source=/dev/null
        source "$scripts/selection.sh"
        # shellcheck source=/dev/null
        source "$scripts/cluster-backup.sh"
      }
      BeforeEach 'load_backup_script'

      It "resolve_node_id identifies primary shards for matching pod"
        cat > "$test_dir/mock_meta/shards_csv" <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
db_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4
db_a,102,db_a,autogen,2,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,"4,5"
db_a,103,db_a,autogen,3,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,"3,4"
CSV
        export DP_TARGET_POD_NAME="influxdb-cluster-data-0"

        When call resolve_node_id
        The status should be success
        The output should include "Deduplication active (Node ID: 4, Pod: influxdb-cluster-data-0). Primary shards assigned to this node: 2"
        The variable dedup_enabled should equal "true"
        The contents of file "$assigned_shards_file" should include "db_a/autogen/101"
        The contents of file "$assigned_shards_file" should include "db_a/autogen/102"
        The contents of file "$assigned_shards_file" should not include "103"
      End

      It "resolve_node_id matches SHOW SERVERS host prefix on exact boundary without colliding with data-10"
        cat > "$test_dir/mock_meta/servers_csv" <<'CSV'
name,id,http_addr,tcp_addr
data_nodes,4,influxdb-cluster-data-10.local:8086,influxdb-cluster-data-10.local:8088
data_nodes,5,influxdb-cluster-data-1.local:8086,influxdb-cluster-data-1.local:8088
CSV
        cat > "$test_dir/mock_meta/shards_csv" <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
db_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4
db_a,102,db_a,autogen,2,2026-01-08T00:00:00Z,2026-01-15T00:00:00Z,2026-01-15T00:00:00Z,5
CSV
        export DP_TARGET_POD_NAME="influxdb-cluster-data-1"

        When call resolve_node_id
        The status should be success
        The output should include "Deduplication active (Node ID: 5, Pod: influxdb-cluster-data-1). Primary shards assigned to this node: 1"
        The contents of file "$assigned_shards_file" should include "db_a/autogen/102"
        The contents of file "$assigned_shards_file" should not include "101"
      End

      It "resolve_node_id falls back cleanly when pod is missing from SHOW SERVERS"
        cat > "$test_dir/mock_meta/shards_csv" <<'CSV'
name,id,database,retention_policy,shard_group,start_time,end_time,expiry_time,owners
db_a,101,db_a,autogen,1,2026-01-01T00:00:00Z,2026-01-08T00:00:00Z,2026-01-08T00:00:00Z,4
CSV
        export DP_TARGET_POD_NAME="influxdb-cluster-data-99"

        When call resolve_node_id
        The status should be success
        The output should include "WARNING: Could not determine current node ID."
        The variable dedup_enabled should equal "false"
      End

      It "build_export_jobs builds jobs for selected DB and RP and collects schema.tsv"
        printf 'db_a\ndb_b\n' > "$test_dir/mock_meta/dbs"
        seed_target_rps db_a "autogen,0s,168h0m0s,2,true"
        seed_target_rps db_b "autogen,0s,168h0m0s,2,true" "rp_30d,720h0m0s,24h0m0s,2,false"
        selection='"db_a","db_b"/"rp_30d"'

        When call build_export_jobs
        The status should be success
        The value "${#jobs[@]}" should equal 8
        The path "$export_dir/db_a/schema.tsv" should be file
        The path "$export_dir/db_b/schema.tsv" should be file
      End

      It "build_export_jobs fails when selected retention policy does not exist"
        printf 'db_a\n' > "$test_dir/mock_meta/dbs"
        seed_target_rps db_a "autogen,0s,168h0m0s,2,true"
        selection='"db_a"/"missing_rp"'

        When call build_export_jobs
        The status should be failure
        The stderr should include "Cannot find retention policy"
      End

      It "write_backup_info writes totalSize JSON and summary line"
        When call write_backup_info 2
        The status should be success
        The output should include "Backup export finished. Total size: 2048 bytes across 2 data export(s)."
        The contents of file "$DP_BACKUP_INFO_FILE" should equal '{"totalSize":"2048"}'
      End
    End

    Context "cluster-restore.sh functions"
      load_restore_script() {
        init_ut_env
        # shellcheck source=/dev/null
        source "$scripts/cluster-common.sh"
        # shellcheck source=/dev/null
        source "$scripts/selection.sh"
        # shellcheck source=/dev/null
        source "$scripts/cluster-restore.sh"
      }
      BeforeEach 'load_restore_script'

      It "check_primary_ordinal returns 0 for ordinal 0 and 1 for non-zero ordinal"
        export POD_FQDN_LIST="cress-influxdb-data-0.headless.svc,cress-influxdb-data-1.headless.svc"
        export DP_DB_HOST="cress-influxdb-data-1.headless.svc"

        When call check_primary_ordinal
        The status should be failure
        The output should include "has ordinal 1 in POD_FQDN_LIST (non-zero); skipping cluster restore."
      End

      It "check_primary_ordinal returns 0 when target pod is the first entry in POD_FQDN_LIST"
        export POD_FQDN_LIST="cress-influxdb-data-2.headless.svc,cress-influxdb-data-3.headless.svc"
        export DP_DB_HOST="cress-influxdb-data-2.headless.svc"

        When call check_primary_ordinal
        The status should be success
      End

      It "parse_restore_params normalizes valid parameters"
        idempotency_policy="import"
        continue_on_error="TRUE"
        replication="2"
        duration="30d"

        When call parse_restore_params
        The status should be success
        The output should include "Restore parameters: idempotency_policy=import, continue_on_error=true, replication=2, duration=30d"
        The variable continue_on_error should equal "true"
      End

      It "parse_restore_params rejects invalid idempotency_policy"
        idempotency_policy="overwrite"

        When call parse_restore_params
        The status should be failure
        The stderr should include "Invalid idempotency_policy value"
      End

      It "parse_restore_params rejects duration values with whitespace or statement separators"
        duration="30d;DROP"

        When call parse_restore_params
        The status should be failure
        The stderr should include "Invalid duration value"
      End

      It "discover_archives detects multi-pod layout and populates target_dbs and file_list"
        seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n'

        When call discover_archives
        The status should be success
        The output should include "Detected multi-pod cluster backup layout."
        The value "${#target_dbs[@]}" should equal 1
        The value "${#file_list[@]}" should equal 1
      End

      It "discover_archives fails fast when schema.tsv metadata is missing"
        mkdir -p "$test_dir/repo/influxdb-cluster-data-0/db_a"
        printf '# DML\ncpu val=1i 1700000000000000000\n' | gzip > "$test_dir/repo/influxdb-cluster-data-0/db_a/db.lp.gz"

        When call discover_archives
        The status should be failure
        The output should include "Detected multi-pod cluster backup layout"
        The stderr should include "No schema.tsv metadata found in backup"
      End

      It "reconcile_schema marks existing RP for skip when idempotency_policy=skip"
        seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n'
        printf 'db_a\n' > "$test_dir/mock_meta/dbs"
        seed_target_rps db_a "autogen,0s,168h0m0s,2,true"
        parse_restore_params >/dev/null
        discover_archives >/dev/null

        When call reconcile_schema
        The status should be success
        The output should include "Retention policy db_a.autogen already exists; skipping import (idempotency_policy=skip)."
        The value "${skip_whole_db[db_a]}" should equal "1"
      End

      It "reconcile_schema re-imports existing RP when idempotency_policy=import"
        seed_backup_archive influxdb-cluster-data-0 db_b rp_30d 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_30d\t720h0m0s\t24h0m0s\t2\tfalse\n'
        seed_target_rps db_b "autogen,0s,168h0m0s,2,true" "rp_30d,24h0m0s,24h0m0s,1,false"
        idempotency_policy="import"
        parse_restore_params >/dev/null
        discover_archives >/dev/null

        When call reconcile_schema
        The status should be success
        The output should include "re-importing data (idempotency_policy=import)"
        The value "${skip_rp_keys[db_b/rp_30d]:-}" should equal ""
      End

      It "reconcile_schema overrides replication and passes duration including INF directly through to DDL"
        seed_backup_archive influxdb-cluster-data-0 db_b rp_7d 'db_b\tautogen\t0s\t168h0m0s\t2\ttrue\ndb_b\trp_7d\t168h0m0s\t24h0m0s\t2\tfalse\n'
        : > "$test_dir/mock_meta/dbs"
        replication="1"
        duration="INF"
        parse_restore_params >/dev/null
        discover_archives >/dev/null

        When call reconcile_schema
        The status should be success
        The output should include "Pre-creating database db_b with default RP autogen (duration=INF, shardDuration=168h0m0s, replication=1)"
        The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE DATABASE "db_b" WITH DURATION INF REPLICATION 1 SHARD DURATION 168h0m0s NAME "autogen"'
        The contents of file "$test_dir/mock_meta/queries.log" should include 'CREATE RETENTION POLICY "rp_7d" ON "db_b" DURATION INF REPLICATION 1 SHARD DURATION 24h0m0s'
      End

      It "run_imports fails loudly when influx -import reports Failed inserts even with zero exit"
        seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n'
        : > "$test_dir/mock_meta/dbs"
        printf '1\n' > "$test_dir/mock_meta/fail_import"
        parse_restore_params >/dev/null
        discover_archives >/dev/null
        reconcile_schema >/dev/null

        When call run_imports
        The status should be failure
        The output should include "Failed 5000 inserts"
        The stderr should include "ERROR: Import failed"
      End

      It "run_imports and verify_restored_schema complete full import and schema check"
        seed_backup_archive influxdb-cluster-data-0 db_a "" 'db_a\tautogen\t0s\t168h0m0s\t2\ttrue\n'
        : > "$test_dir/mock_meta/dbs"
        parse_restore_params >/dev/null
        discover_archives >/dev/null
        reconcile_schema >/dev/null
        run_imports >/dev/null

        When call verify_restored_schema
        The status should be success
        The output should include "Verifying target retention policies against expected schema..."
        The value "${file_status[0]}" should equal "succeeded"
      End
    End
  End
End
