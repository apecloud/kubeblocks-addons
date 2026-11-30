# shellcheck shell=bash

: "${DP_BACKUP_INFO_FILE:?}"
data_dir="${DATA_DIR:-/var/lib/influxdb}"
source_data_root="${SOURCE_DATA_DIR:-${data_dir}/data}"
source_wal_root="${SOURCE_WAL_DIR:-${data_dir}/wal}"
export_dir="${work_dir}/exports"
uploaded_dir="${work_dir}/uploaded"
parallel_jobs="${BACKUP_CONCURRENCY:-${DP_BACKUP_PARALLELISM:-4}}"
dedup_enabled=false
assigned_shards_file="${work_dir}/assigned_shards.txt"

mkdir -p "${export_dir}" "${uploaded_dir}"

cleanup_stage_dirs() {
  local status=$?
  local d
  for d in "${data_dir}" "$(dirname "${source_data_root}")" "$(dirname "${source_wal_root}")"; do
    rm -rf "${d}"/.stage_export_* 2>/dev/null || true
  done
  cleanup "$status"
}
trap cleanup_stage_dirs EXIT INT TERM

collect_db_schema() {
  local database=$1
  local database_key=$2
  local policy_cache_file="${work_dir}/policy_${database_key}"
  local schema_dir="${export_dir}/${database_key}"
  local schema_file="${schema_dir}/schema.tsv"

  if [[ ! -f "$policy_cache_file" ]]; then
    influx_query -database "$database" -format csv -execute 'SHOW RETENTION POLICIES' > "$policy_cache_file"
  fi
  if [[ ! -f "$schema_file" ]]; then
    mkdir -p "$schema_dir"
    if ! write_schema_tsv_from_csv "$database" "$policy_cache_file" "$schema_file"; then
      printf 'Failed to collect retention policies for database %q\n' "$database" >&2
      exit 1
    fi
  fi
}

echo "Starting InfluxDB cluster data export on $(hostname)..."
echo "Export concurrency: ${parallel_jobs}"

# ---------------------------------------------------------
# Deduplication Scheme 1: Min Owner ID Shard Arbitration
# ---------------------------------------------------------
if [[ "${INFLUX_EXPORT_DEDUP:-true}" != "false" ]]; then
  echo "Checking cluster shard distribution for replica deduplication..."
  shards_csv=$(influx_query -format csv -execute "SHOW SHARDS" 2>/dev/null || true)
  if [[ "$shards_csv" =~ "shard_group" ]]; then
    my_node_id=""

    target_pod="${DP_TARGET_POD_NAME:-${DP_TARGET_RELATIVE_PATH:-$(basename "${DP_BACKUP_BASE_PATH}")}}"
    echo "Deduplication: Target pod identified as '${target_pod}'"

    # Find node ID from SHOW SERVERS (InfluxDB cluster topology)
    servers_csv=$(influx_query -format csv -execute "SHOW SERVERS" 2>/dev/null || true)
    if [[ "$servers_csv" =~ "data_nodes" ]]; then
      my_node_id=$(echo "$servers_csv" | awk -F',' -v p="$target_pod" '
        function addr_matches_pod(addr, pod,    host, first_label) {
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", addr)
          sub(/\r$/, "", addr)
          sub(/^[a-zA-Z0-9+.-]+:\/\//, "", addr)
          host = addr
          sub(/:[0-9]+$/, "", host)
          first_label = host
          sub(/\..*$/, "", first_label)
          return (host == pod || first_label == pod)
        }
        $1 == "data_nodes" && (addr_matches_pod($3, p) || addr_matches_pod($4, p)) {
          if ($2 ~ /^[0-9]+$/) {
            print $2
            exit
          }
        }
      ')
    fi

    if [[ -n "$my_node_id" && "$my_node_id" =~ ^[0-9]+$ ]]; then
      echo "$shards_csv" | awk -F',' -v my_id="$my_node_id" '
        $1 != "name" && $2 ~ /^[0-9]+$/ {
          s_id = $2
          db = $3
          rp = $4
          min_id = ""
          for (f = 9; f <= NF; f++) {
            val = $f
            gsub(/[^0-9]/, "", val)
            if (val ~ /^[0-9]+$/) {
              id = val + 0
              if (min_id == "" || id < min_id) {
                min_id = id
              }
            }
          }
          if (min_id != "" && min_id == my_id) {
            print db "/" rp "/" s_id
          }
        }
      ' > "$assigned_shards_file"

      assigned_count=$(wc -l < "$assigned_shards_file" | tr -d ' ')
      echo "Deduplication active (Node ID: ${my_node_id}, Pod: ${target_pod}). Primary shards assigned to this node: ${assigned_count}"
      dedup_enabled=true
    else
      echo "WARNING: Could not determine current node ID. Exporting all local shards without deduplication."
    fi
  else
    echo "WARNING: SHOW SHARDS unavailable. Exporting all local shards without deduplication."
  fi
fi

jobs=()
job_idx=0
if [[ -n "${selection:-}" ]]; then
  parse_selection "${selection:-}" 1 || { echo "Invalid or empty InfluxDB DB/RP selection" >&2; exit 1; }
  declare -A whole_databases=()
  declare -A exported=()
  for i in "${!parents[@]}"; do
    if [[ -z "${children[i]}" ]]; then
      database_key=$(encode_archive_name "${parents[i]}")
      whole_databases["$database_key"]=1
    fi
  done
  for i in "${!parents[@]}"; do
    database=${parents[i]}
    retention=${children[i]}
    if [[ "$database" == _internal ]]; then
      echo "skip selected _internal database" >&2
      continue
    fi
    database_key=$(encode_archive_name "$database")
    if [[ -n "$retention" && -n "${whole_databases[$database_key]:-}" ]]; then
      continue
    fi
    key=$(cluster_archive_path "$database" "$retention")
    if [[ -n "${exported[$key]:-}" ]]; then
      continue
    fi
    # Check and collect metadata once per DB. An existing RP can have no local shards.
    collect_db_schema "$database" "$database_key"
    if [[ -n "$retention" ]]; then
      policies=$(cat "${work_dir}/policy_${database_key}")
      # The RP name is the first CSV field, quoted when it contains a comma or newline.
      if [[ "$policies" != *$'\n'"\"$retention\","* ]] &&
        [[ "$retention" == *[,$'\r\n']* || "$policies" != *$'\n'"$retention,"* ]]; then
        printf 'Cannot find retention policy %q in database %q\n' "$retention" "$database" >&2
        exit 1
      fi
    fi
    exported["$key"]=1
    jobs+=("$database" "rp:$retention" "$key" "${uploaded_dir}/${job_idx}")
    job_idx=$((job_idx + 1))
  done
else
  db_source=$(influx_query -execute 'SHOW DATABASES' | tail -n +4)
  while IFS= read -r database; do
    if [[ -n "$database" && "$database" != _internal ]]; then
      database_key=$(encode_archive_name "$database")
      collect_db_schema "$database" "$database_key"
      key=$(cluster_archive_path "$database")
      jobs+=("$database" "rp:" "$key" "${uploaded_dir}/${job_idx}")
      job_idx=$((job_idx + 1))
    fi
  done <<< "$db_source"
fi

if (( ${#jobs[@]} )); then
  export -f get_fs_device_id
  # Keep all trailing args nonempty, even for a whole-database export.
  # shellcheck disable=SC2016
  printf '%s\0' "${jobs[@]}" | xargs -0 -r -n 4 -P "$parallel_jobs" bash -c '
    set -euo pipefail
    data_dir="$1"
    source_data_root="$2"
    source_wal_root="$3"
    assigned_file="$4"
    dedup_enabled="$5"
    database="$6"
    retention="${7#rp:}"
    remote_key="$8"
    marker_file="$9"

    stage_data_base=""
    stage_wal_base=""
    cleanup_worker() {
      rm -rf "${stage_data_base:-}" "${stage_wal_base:-}" 2>/dev/null || true
    }
    trap cleanup_worker EXIT INT TERM

    source_data_dir="$source_data_root"
    source_wal_dir="$source_wal_root"

    link_shard() {
      local rp_name="$1"
      local s_dir="$2"
      local s_id
      s_id=$(basename "$s_dir")
      if grep -qFx "${database}/${rp_name}/${s_id}" "$assigned_file"; then
        mkdir -p "${stage_data_dir}/${database}/${rp_name}"
        cp -al "${s_dir}" "${stage_data_dir}/${database}/${rp_name}/"
        if [[ -d "${source_wal_root}/${database}/${rp_name}/${s_id}" ]]; then
          mkdir -p "${stage_wal_dir}/${database}/${rp_name}"
          cp -al "${source_wal_root}/${database}/${rp_name}/${s_id}" "${stage_wal_dir}/${database}/${rp_name}/"
        fi
        return 0
      fi
      return 1
    }

    maybe_push_stream() {
      local target_key="$1"
      local done_marker="$2"
      local first_line=""
      if IFS= read -r first_line; then
        printf "Streaming export to %s...\n" "$target_key"
        {
          printf "%s\n" "$first_line"
          cat
        } | gzip -c | datasafed push - "$target_key"
        touch "$done_marker"
      fi
    }

    if [[ "$dedup_enabled" == "true" && -f "$assigned_file" ]]; then
      data_dev=$(get_fs_device_id "$source_data_root")
      wal_dev=$(get_fs_device_id "$source_wal_root")

      if [[ "$data_dev" == "$wal_dev" && -d "$data_dir" && "$(get_fs_device_id "$data_dir")" == "$data_dev" ]]; then
        stage_data_base=$(mktemp -d "${data_dir}/.stage_export_XXXXXX")
        stage_data_dir="${stage_data_base}/data"
        stage_wal_dir="${stage_data_base}/wal"
      else
        data_stage_parent=$(dirname "${source_data_root}")
        wal_stage_parent=$(dirname "${source_wal_root}")
        if [[ "$(get_fs_device_id "$data_stage_parent")" != "$data_dev" || "$(get_fs_device_id "$wal_stage_parent")" != "$wal_dev" ]]; then
          printf "Stage parent directory must reside on the same filesystem as source data/wal dirs (%s, %s)\n" \
            "$source_data_root" "$source_wal_root" >&2
          exit 1
        fi
        stage_data_base=$(mktemp -d "${data_stage_parent}/.stage_export_data_XXXXXX")
        stage_wal_base=$(mktemp -d "${wal_stage_parent}/.stage_export_wal_XXXXXX")
        stage_data_dir="${stage_data_base}"
        stage_wal_dir="${stage_wal_base}"
      fi
      mkdir -p "${stage_data_dir}/${database}" "${stage_wal_dir}/${database}"

      matched_shards=0
      if [[ -n "$retention" ]]; then
        if [[ -d "${source_data_root}/${database}/${retention}" ]]; then
          for s_dir in "${source_data_root}/${database}/${retention}"/*; do
            [[ -d "$s_dir" ]] || continue
            if link_shard "$retention" "$s_dir"; then
              matched_shards=$((matched_shards + 1))
            fi
          done
        fi
      else
        if [[ -d "${source_data_root}/${database}" ]]; then
          for rp_dir in "${source_data_root}/${database}"/*; do
            [[ -d "$rp_dir" ]] || continue
            rp=$(basename "$rp_dir")
            for s_dir in "${rp_dir}"/*; do
              [[ -d "$s_dir" ]] || continue
              if link_shard "$rp" "$s_dir"; then
                matched_shards=$((matched_shards + 1))
              fi
            done
          done
        fi
      fi

      if [[ $matched_shards -eq 0 ]]; then
        exit 0
      fi
      source_data_dir="$stage_data_dir"
      source_wal_dir="$stage_wal_dir"
    fi

    args=(-datadir "$source_data_dir" -waldir "$source_wal_dir" -database "$database" -out -)
    if [[ -n "$retention" ]]; then
      args+=(-retention "$retention")
    fi

    set +e
    influx_inspect export "${args[@]}" \
      | awk '\''
          BEGIN { emit = 0; has_data = 0; buf = "" }
          /^# DML$/ { emit = 1 }
          emit {
            if (has_data) {
              print
            } else if ($0 ~ /^#/ || $0 ~ /^[[:space:]]*$/) {
              buf = buf $0 "\n"
            } else {
              has_data = 1
              printf "%s%s\n", buf, $0
              buf = ""
            }
          }
        '\'' \
      | maybe_push_stream "$remote_key" "$marker_file"
    pipe_rc=("${PIPESTATUS[@]}")
    set -e

    if [[ "${pipe_rc[0]}" -ne 0 || "${pipe_rc[1]}" -ne 0 || "${pipe_rc[2]}" -ne 0 ]]; then
      exit 1
    fi
  ' _ "$data_dir" "$source_data_root" "$source_wal_root" "$assigned_shards_file" "$dedup_enabled"
fi

echo "Streaming data exports completed. Uploading schema metadata..."
uploaded_files=()
for f in "$export_dir"/*/schema.tsv; do
  [ -f "${f}" ] || continue
  file_name=${f#"$export_dir/"}
  echo "Uploading ${file_name}..."
  datasafed push "${f}" "${file_name}"
  uploaded_files+=("${f}")
done

exported_count=$(find "$uploaded_dir" -type f | wc -l | tr -d ' ')

if [ "${exported_count}" -eq 0 ]; then
  echo "No data points exported on this node. Streaming empty marker."
  printf '# DML\n' | gzip -c | datasafed push - "export_empty.lp.gz"
fi

# Calculate total size across all uploaded files for this pod
total_size=$(datasafed stat / | awk '$1 == "TotalSize:" {print $2}')
if [[ -z "$total_size" || ! "$total_size" =~ ^[0-9]+$ ]]; then
  total_size=0
  for f in "${uploaded_files[@]}"; do
    [ -f "${f}" ] || continue
    sz=$(stat -c%s "${f}" 2>/dev/null || stat -f%z "${f}")
    total_size=$((total_size + sz))
  done
fi

[[ "$total_size" =~ ^[0-9]+$ ]] || { echo "Invalid backup size" >&2; exit 1; }
printf '{"totalSize":"%s"}' "$total_size" > "${DP_BACKUP_INFO_FILE}"
echo "Backup export finished. Total size: ${total_size} bytes across ${exported_count} data export(s)."
