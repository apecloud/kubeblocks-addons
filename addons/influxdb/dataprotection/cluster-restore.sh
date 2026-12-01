# shellcheck shell=bash

target_pod="${DP_TARGET_POD_NAME:-${DP_DB_HOST%%.*}}"
target_pod="${target_pod%%:*}"
if [[ -n "${POD_FQDN_LIST:-}" ]]; then
  if pod_ordinal=$(get_pod_ordinal "$target_pod"); then
    if [[ "$pod_ordinal" -ne 0 ]]; then
      echo "Target pod ${target_pod} has ordinal ${pod_ordinal} in POD_FQDN_LIST (non-zero); skipping cluster restore."
      exit 0
    fi
  else
    echo "WARNING: Target pod ${target_pod} not found in POD_FQDN_LIST (${POD_FQDN_LIST}); proceeding with cluster restore." >&2
  fi
fi

echo "Starting InfluxDB cluster restore (import)..."

restore_replication="${replication:-${RESTORE_REPLICATION:-}}"
restore_duration="${duration:-${RESTORE_DURATION:-}}"
existing_db_policy="${existing_db_policy:-${RESTORE_EXISTING_DB_POLICY:-merge_strict}}"
continue_on_error="${continue_on_error:-${RESTORE_CONTINUE_ON_ERROR:-false}}"

normalize_influx_duration() {
  local raw=$1
  local rest total=0 num unit mult h m s
  case "${raw,,}" in
    inf|0)
      printf '0s'
      return 0
      ;;
  esac
  rest="$raw"
  [[ -n "$rest" ]] || return 1
  while [[ -n "$rest" ]]; do
    if [[ "$rest" =~ ^([0-9]+)([wdhms])(.*)$ ]]; then
      num=$((10#${BASH_REMATCH[1]}))
      unit="${BASH_REMATCH[2]}"
      rest="${BASH_REMATCH[3]}"
      case "$unit" in
        w) mult=604800 ;;
        d) mult=86400 ;;
        h) mult=3600 ;;
        m) mult=60 ;;
        s) mult=1 ;;
      esac
      total=$((total + num * mult))
    else
      return 1
    fi
  done
  if (( total == 0 )); then
    printf '0s'
    return 0
  fi
  h=$((total / 3600))
  m=$(((total % 3600) / 60))
  s=$((total % 60))
  if (( h > 0 )); then
    printf '%dh%dm%ds' "$h" "$m" "$s"
  elif (( m > 0 )); then
    printf '%dm%ds' "$m" "$s"
  else
    printf '%ds' "$s"
  fi
}

case "$existing_db_policy" in
  merge_strict|keep) ;;
  *)
    printf 'Invalid existing_db_policy value: %q (supported: merge_strict, keep)\n' "$existing_db_policy" >&2
    exit 1
    ;;
esac

case "${continue_on_error,,}" in
  true|false) continue_on_error="${continue_on_error,,}" ;;
  *)
    printf 'Invalid continue_on_error value: %q (supported: true, false)\n' "$continue_on_error" >&2
    exit 1
    ;;
esac

if [[ -n "$restore_replication" ]] && [[ ! "$restore_replication" =~ ^[0-9]+$ || "$restore_replication" -lt 1 ]]; then
  printf 'Invalid replication value: %q\n' "$restore_replication" >&2
  exit 1
fi

if [[ -n "$restore_duration" ]]; then
  if ! restore_duration=$(normalize_influx_duration "$restore_duration"); then
    printf 'Invalid duration value: %q (e.g. 0s, INF, 24h, 30d, 720h0m0s)\n' "$restore_duration" >&2
    exit 1
  fi
fi

echo "Restore parameters: existing_db_policy=${existing_db_policy}, continue_on_error=${continue_on_error}, replication=${restore_replication:-<source>}, duration=${restore_duration:-<source>}"

mkdir -p "${work_dir}/downloads" "${work_dir}/logs" "${work_dir}/schemas"

# In a multi-pod cluster backup, KubeBlocks places each pod's backup under:
#   <parent_base_path>/<pod-name>/...
# When running restore on ANY single pod, we discover and restore archives across all pods.
if [[ -n ${DP_BACKUP_ROOT_PATH:-} && -n ${DP_BACKUP_NAME:-} ]]; then
  parent_base_path="${DP_BACKUP_ROOT_PATH}/${DP_BACKUP_NAME}"
else
  parent_base_path="$(dirname "${DP_BACKUP_BASE_PATH}")"
fi

pod_dir="${DP_TARGET_RELATIVE_PATH:-$(basename "${DP_BACKUP_BASE_PATH}")}"
parent_entries=$(DATASAFED_BACKEND_BASE_PATH="${parent_base_path}" datasafed list -r / 2>/dev/null || true)

if [[ "$parent_base_path" != "$DP_BACKUP_BASE_PATH" ]] && echo "$parent_entries" | grep -qE "^/?${pod_dir}/(selected/|[^/]+/(db\.lp\.gz|rp/|schema\.tsv)|export.*\.lp\.gz)"; then
  echo "Detected multi-pod cluster backup layout. Scanning all pod directories under ${parent_base_path}..."
  export DATASAFED_BACKEND_BASE_PATH="${parent_base_path}"
  all_entries="$parent_entries"
else
  all_entries=$(datasafed list -r / 2>/dev/null || true)
fi

schema_path='(^|.*/)([^/]+)/schema\.tsv$'
rp_path='(^|.*/)(selected/)?([^/]+)/rp/([^/]+)/data\.lp\.gz$'
db_path='(^|.*/)(selected/)?([^/]+)/db\.lp\.gz$'

declare -A schema_relpaths_by_db=()
declare -A has_whole_db_archive=()
schema_dbs=()

while IFS= read -r relpath; do
  [ -n "$relpath" ] || continue
  relpath=${relpath#/}
  if [[ "$relpath" =~ $schema_path ]]; then
    encoded_db=${BASH_REMATCH[2]}
    if [[ -z "${schema_relpaths_by_db[$encoded_db]:-}" ]]; then
      schema_dbs+=("$encoded_db")
      schema_relpaths_by_db["$encoded_db"]="$relpath"
    else
      schema_relpaths_by_db["$encoded_db"]+=$'\n'"$relpath"
    fi
  elif [[ "$relpath" =~ $db_path ]]; then
    encoded_db=${BASH_REMATCH[3]}
    has_whole_db_archive["$encoded_db"]=1
  fi
done <<< "$all_entries"

# Pull and verify consistency of schema.tsv across pods for a given encoded_db.
load_db_schema() {
  local encoded_db=$1
  local merged_file="${work_dir}/schemas/${encoded_db}.tsv"
  local relpaths=${schema_relpaths_by_db[$encoded_db]:-}
  local idx=0 relpath tmp_schema existing_spec spec
  declare -A seen_rp_spec=()

  if [[ -f "$merged_file" ]]; then
    return 0
  fi
  if [[ -z "$relpaths" ]]; then
    decode_archive_name "$encoded_db"
    printf 'Missing schema.tsv metadata for database %q\n' "$decoded_name" >&2
    return 1
  fi

  : > "$merged_file"
  while IFS= read -r relpath; do
    [ -n "$relpath" ] || continue
    tmp_schema="${work_dir}/schemas/${encoded_db}.${idx}.tsv"
    idx=$((idx + 1))
    if ! datasafed pull "/${relpath#/}" "$tmp_schema"; then
      printf 'Cannot read schema metadata %q\n' "$relpath" >&2
      return 1
    fi
    while IFS=$'\t' read -r row_db row_rp dur shard_dur rep is_def; do
      [ -n "$row_db" ] || continue
      if [[ "$row_db" != "$encoded_db" ]]; then
        printf 'Mismatched database key %q in %q\n' "$row_db" "$relpath" >&2
        return 1
      fi
      spec="${dur}"$'\t'"${shard_dur}"$'\t'"${rep}"$'\t'"${is_def}"
      existing_spec=${seen_rp_spec[$row_rp]:-}
      if [[ -z "$existing_spec" ]]; then
        seen_rp_spec["$row_rp"]="$spec"
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$row_db" "$row_rp" "$dur" "$shard_dur" "$rep" "$is_def" >> "$merged_file"
      elif [[ "$existing_spec" != "$spec" ]]; then
        decode_archive_name "$encoded_db"
        local db_name="$decoded_name"
        decode_archive_name "$row_rp"
        printf 'Conflicting schema.tsv metadata across pods for database %q, retention policy %q\n' "$db_name" "$decoded_name" >&2
        return 1
      fi
    done < "$tmp_schema"
    rm -f "$tmp_schema"
  done <<< "$relpaths"

  [[ -s "$merged_file" ]] || {
    decode_archive_name "$encoded_db"
    printf 'Empty schema.tsv metadata for database %q\n' "$decoded_name" >&2
    return 1
  }
}

target_dbs=()
declare -A target_db_seen=()
declare -A target_whole_db=()
declare -A target_rps_by_db=()
file_list=()
file_db_list=()
file_rp_list=()
file_status=()
file_reason=()

add_import_file() {
  file_list+=("$1")
  file_db_list+=("$2")
  file_rp_list+=("$3")
  file_status+=("pending")
  file_reason+=("")
}

add_target_db() {
  local encoded_db=$1
  if [[ -z "${target_db_seen[$encoded_db]:-}" ]]; then
    target_db_seen["$encoded_db"]=1
    target_dbs+=("$encoded_db")
  fi
}

if [[ -n ${selection:-} ]]; then
  parse_selection "$selection" 1 || { echo "Invalid InfluxDB DB/RP restore selection" >&2; exit 1; }
  for idx in "${!parents[@]}"; do
    req_db="${parents[idx]}"
    req_rp="${children[idx]}"
    encoded_db=$(encode_archive_name "$req_db")
    load_db_schema "$encoded_db" || exit 1
    add_target_db "$encoded_db"

    if [[ -z "$req_rp" ]]; then
      target_whole_db["$encoded_db"]=1
    else
      encoded_rp=$(encode_archive_name "$req_rp")
      if ! awk -F'\t' -v rp="$encoded_rp" '$2 == rp { found=1; exit } END { exit (found ? 0 : 1) }' "${work_dir}/schemas/${encoded_db}.tsv"; then
        printf 'Cannot read backup for database %q, retention policy %q\n' "$req_db" "$req_rp" >&2
        exit 1
      fi
      if [[ -n "${has_whole_db_archive[$encoded_db]:-}" ]] && ! echo "$all_entries" | grep -qE "(^|/)(selected/)?${encoded_db}/rp/${encoded_rp}/data\.lp\.gz$"; then
        printf 'Cannot selectively restore retention policy %q from whole-database archive %q\n' "$req_rp" "$req_db" >&2
        exit 1
      fi
      target_rps_by_db["$encoded_db"]+="${encoded_rp}"$'\n'
    fi
  done

  while IFS= read -r relpath; do
    [ -n "$relpath" ] || continue
    relpath=${relpath#/}
    if [[ "$relpath" =~ $rp_path ]]; then
      encoded_db=${BASH_REMATCH[3]}
      encoded_rp=${BASH_REMATCH[4]}
      decode_archive_name "$encoded_db"
      entry_db="$decoded_name"
      decode_archive_name "$encoded_rp"
      entry_rp="$decoded_name"
      for idx in "${!parents[@]}"; do
        req_db="${parents[idx]}"
        req_rp="${children[idx]}"
        if [[ "$req_db" == "$entry_db" && ( -z "$req_rp" || "$req_rp" == "$entry_rp" ) ]]; then
          add_import_file "$relpath" "$encoded_db" "$encoded_rp"
          break
        fi
      done
    elif [[ "$relpath" =~ $db_path ]]; then
      encoded_db=${BASH_REMATCH[3]}
      decode_archive_name "$encoded_db"
      entry_db="$decoded_name"
      for idx in "${!parents[@]}"; do
        req_db="${parents[idx]}"
        req_rp="${children[idx]}"
        if [[ "$req_db" == "$entry_db" && -z "$req_rp" ]]; then
          add_import_file "$relpath" "$encoded_db" ""
          break
        fi
      done
    fi
  done <<< "$all_entries"
else
  if [ ${#schema_dbs[@]} -eq 0 ]; then
    echo "ERROR: No schema.tsv metadata found in backup." >&2
    exit 1
  fi
  for encoded_db in "${schema_dbs[@]}"; do
    load_db_schema "$encoded_db" || exit 1
    add_target_db "$encoded_db"
    target_whole_db["$encoded_db"]=1
  done
  while IFS= read -r relpath; do
    [ -n "$relpath" ] || continue
    relpath=${relpath#/}
    if [[ "$relpath" =~ $rp_path ]]; then
      add_import_file "$relpath" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"
    elif [[ "$relpath" =~ $db_path ]]; then
      add_import_file "$relpath" "${BASH_REMATCH[3]}" ""
    fi
  done <<< "$all_entries"
fi

if [ ${#target_dbs[@]} -eq 0 ]; then
  echo "ERROR: No matching databases found to restore." >&2
  exit 1
fi

# Wait for InfluxDB cluster service to be accessible
echo "Connecting to InfluxDB at ${INFLUX_HOST}:${INFLUX_PORT}..."
until influx_query -execute "SHOW DATABASES" >/dev/null 2>&1; do
  echo "Waiting for InfluxDB to be ready..."
  sleep 3
done

# Discover target cluster data node count to constrain REPLICATION <= target_node_n
servers_csv=$(influx_query -format csv -execute "SHOW SERVERS" 2>/dev/null || true)
target_node_n=0
if [[ "$servers_csv" =~ "data_nodes" ]]; then
  target_node_n=$(echo "$servers_csv" | awk -F',' '$1 == "data_nodes" { c++ } END { print c+0 }')
fi
if [[ ! "$target_node_n" =~ ^[0-9]+$ || "$target_node_n" -lt 1 ]]; then
  echo "WARNING: Could not determine target data node count from SHOW SERVERS; assuming 1."
  target_node_n=1
fi
echo "Target cluster data node count: ${target_node_n}"

compute_target_replica_n() {
  local src_rep=$1
  local db_name=$2
  local rp_name=$3
  local desired="$src_rep"

  if [[ -n "$restore_replication" ]]; then
    desired="$restore_replication"
  fi

  if [[ "$desired" -lt 1 ]]; then
    desired=1
  fi
  if [[ "$desired" -gt "$target_node_n" ]]; then
    printf 'WARNING: Clamping replication factor for %s.%s from %s to target node count %s\n' \
      "$db_name" "$rp_name" "$desired" "$target_node_n" >&2
    desired="$target_node_n"
  fi
  printf '%s' "$desired"
}

dump_target_rp_tsv() {
  local db_name=$1 out_tsv=$2
  local csv_file="${work_dir}/schemas/tmp_rp.csv"
  local rp_name dur shard_dur rep is_def
  influx_query -database "$db_name" -format csv -execute 'SHOW RETENTION POLICIES' > "$csv_file"
  : > "$out_tsv"
  while IFS= read -r -d '' rp_name \
    && IFS= read -r -d '' dur \
    && IFS= read -r -d '' shard_dur \
    && IFS= read -r -d '' rep \
    && IFS= read -r -d '' is_def; do
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$(encode_archive_name "$rp_name")" "$dur" "$shard_dur" "$rep" "$is_def" >> "$out_tsv"
  done < <(parse_rp_csv_records < "$csv_file")
  rm -f "$csv_file"
}

build_create_rp_stmt() {
  local mode=$1 db_q=$2 rp_q=$3 dur=$4 shard_dur=$5 rep=$6
  local stmt
  if [[ "$mode" == "db" ]]; then
    stmt="CREATE DATABASE ${db_q} WITH DURATION ${dur} REPLICATION ${rep}"
    if [[ -n "$shard_dur" && "$shard_dur" != "0s" ]]; then
      stmt+=" SHARD DURATION ${shard_dur}"
    fi
    stmt+=" NAME ${rp_q}"
  else
    stmt="CREATE RETENTION POLICY ${rp_q} ON ${db_q} DURATION ${dur} REPLICATION ${rep}"
    if [[ -n "$shard_dur" && "$shard_dur" != "0s" ]]; then
      stmt+=" SHARD DURATION ${shard_dur}"
    fi
  fi
  printf '%s' "$stmt"
}

# Pre-create databases and retention policies idempotently using real schema metadata
declare -A existing_dbs=()
while IFS= read -r db_line; do
  [ -n "$db_line" ] || continue
  existing_dbs["$(encode_archive_name "$db_line")"]=1
done < <(influx_query -execute 'SHOW DATABASES' | tail -n +4)

declare -A expected_rp_specs=()
declare -A pre_existing_db=()
for encoded_db in "${target_dbs[@]}"; do
  decode_archive_name "$encoded_db"
  db_name="$decoded_name"
  q_db=$(quote_influx_ident "$db_name")
  schema_file="${work_dir}/schemas/${encoded_db}.tsv"

  def_rp="" def_dur="" def_shard_dur="" def_rep=""
  declare -A scope_rp_order=()
  ordered_scope_rps=()

  while IFS=$'\t' read -r _row_db row_rp dur shard_dur src_rep is_def; do
    decode_archive_name "$row_rp"
    rp_name="$decoded_name"
    t_dur="$dur"
    if [[ -n "$restore_duration" ]]; then
      t_dur="$restore_duration"
    fi
    t_rep=$(compute_target_replica_n "$src_rep" "$db_name" "$rp_name")
    spec="${t_dur}"$'\t'"${shard_dur}"$'\t'"${t_rep}"$'\t'"${is_def}"
    if [[ "$is_def" == "true" ]]; then
      def_rp="$rp_name"
      def_dur="$t_dur"
      def_shard_dur="$shard_dur"
      def_rep="$t_rep"
    fi
    if [[ -n "${target_whole_db[$encoded_db]:-}" ]] || printf '%s' "${target_rps_by_db[$encoded_db]:-}" | grep -qFx "$row_rp"; then
      if [[ -z "${scope_rp_order[$row_rp]:-}" ]]; then
        scope_rp_order["$row_rp"]=1
        ordered_scope_rps+=("$row_rp")
        expected_rp_specs["${encoded_db}/${row_rp}"]="$spec"
      fi
    fi
  done < "$schema_file"

  if [[ -z "$def_rp" ]]; then
    printf 'No default retention policy found in schema.tsv for database %q\n' "$db_name" >&2
    exit 1
  fi

  if [[ -z "${existing_dbs[$encoded_db]:-}" ]]; then
    echo "Pre-creating database ${db_name} with default RP ${def_rp} (duration=${def_dur}, shardDuration=${def_shard_dur}, replication=${def_rep})..."
    stmt=$(build_create_rp_stmt db "$q_db" "$(quote_influx_ident "$def_rp")" "$def_dur" "$def_shard_dur" "$def_rep")
    influx_query -execute "$stmt"

    for row_rp in "${ordered_scope_rps[@]}"; do
      decode_archive_name "$row_rp"
      rp_name="$decoded_name"
      [[ "$rp_name" != "$def_rp" ]] || continue
      IFS=$'\t' read -r dur shard_dur t_rep _is_def <<< "${expected_rp_specs["${encoded_db}/${row_rp}"]}"
      echo "Pre-creating retention policy ${db_name}.${rp_name} (duration=${dur}, shardDuration=${shard_dur}, replication=${t_rep})..."
      stmt=$(build_create_rp_stmt rp "$q_db" "$(quote_influx_ident "$rp_name")" "$dur" "$shard_dur" "$t_rep")
      influx_query -execute "$stmt"
    done
  else
    pre_existing_db["$encoded_db"]=1
    echo "Database ${db_name} already exists on target (policy=${existing_db_policy}). Checking retention policies..."
    target_rp_tsv="${work_dir}/schemas/target_${encoded_db}.tsv"
    dump_target_rp_tsv "$db_name" "$target_rp_tsv"

    for row_rp in "${ordered_scope_rps[@]}"; do
      decode_archive_name "$row_rp"
      rp_name="$decoded_name"
      exp_spec="${expected_rp_specs["${encoded_db}/${row_rp}"]}"
      cur_spec=$(awk -F'\t' -v rp="$row_rp" '$1 == rp { print $2 "\t" $3 "\t" $4 "\t" $5; exit }' "$target_rp_tsv")
      if [[ -n "$cur_spec" ]]; then
        if [[ "$cur_spec" != "$exp_spec" ]]; then
          if [[ "$existing_db_policy" == "keep" ]]; then
            printf 'INFO: Keeping existing retention policy %q.%q (%s) instead of source (%s)\n' \
              "$db_name" "$rp_name" "${cur_spec//$'\t'/, }" "${exp_spec//$'\t'/, }"
          else
            printf 'Retention policy conflict on existing database %q, policy %q: expected (%s), got (%s)\n' \
              "$db_name" "$rp_name" "${exp_spec//$'\t'/, }" "${cur_spec//$'\t'/, }" >&2
            exit 1
          fi
        fi
      else
        IFS=$'\t' read -r dur shard_dur t_rep is_def <<< "$exp_spec"
        if [[ "$is_def" == "true" && "$existing_db_policy" != "keep" ]]; then
          printf 'Default retention policy %q missing on existing database %q; refusing to overwrite existing default RP\n' \
            "$rp_name" "$db_name" >&2
          exit 1
        fi
        echo "Creating missing retention policy ${db_name}.${rp_name} (duration=${dur}, shardDuration=${shard_dur}, replication=${t_rep})..."
        stmt=$(build_create_rp_stmt rp "$q_db" "$(quote_influx_ident "$rp_name")" "$dur" "$shard_dur" "$t_rep")
        influx_query -execute "$stmt"
      fi
    done
  fi
  unset scope_rp_order
done

_emit_restore_summary() {
  local overall=$1
  local succeeded_cnt=0 failed_cnt=0 pending_cnt=0
  local idx sel_token retry_sel=""
  declare -A retry_seen=()

  for idx in "${!file_list[@]}"; do
    case "${file_status[idx]}" in
      succeeded) succeeded_cnt=$((succeeded_cnt + 1)) ;;
      failed) failed_cnt=$((failed_cnt + 1)) ;;
      *) pending_cnt=$((pending_cnt + 1)) ;;
    esac
  done

  printf '=== RESTORE SUMMARY (STATUS=%s) ===\n' "$overall"
  printf 'SUCCEEDED_COUNT=%d FAILED_COUNT=%d PENDING_COUNT=%d\n' "$succeeded_cnt" "$failed_cnt" "$pending_cnt"
  for idx in "${!file_list[@]}"; do
    decode_archive_name "${file_db_list[idx]}"
    local db_n="$decoded_name"
    local rp_n=""
    if [[ -n "${file_rp_list[idx]}" ]]; then
      decode_archive_name "${file_rp_list[idx]}"
      rp_n="$decoded_name"
    fi
    local target_label="db=\"${db_n}\""
    sel_token="\"${db_n}\""
    if [[ -n "$rp_n" ]]; then
      target_label+=" rp=\"${rp_n}\""
      sel_token="\"${db_n}\"/\"${rp_n}\""
    fi
    case "${file_status[idx]}" in
      succeeded)
        printf 'SUCCEEDED: %s [%s]\n' "${file_list[idx]}" "$target_label"
        ;;
      failed)
        printf 'FAILED: %s [%s] (%s)\n' "${file_list[idx]}" "$target_label" "${file_reason[idx]}"
        if [[ -z "${retry_seen[$sel_token]:-}" ]]; then
          retry_seen["$sel_token"]=1
          retry_sel+="${retry_sel:+,}${sel_token}"
        fi
        ;;
      *)
        printf 'PENDING: %s [%s]\n' "${file_list[idx]}" "$target_label"
        if [[ -z "${retry_seen[$sel_token]:-}" ]]; then
          retry_seen["$sel_token"]=1
          retry_sel+="${retry_sel:+,}${sel_token}"
        fi
        ;;
    esac
  done
  if [[ -n "$retry_sel" ]]; then
    printf 'RETRY_SELECTION=%s\n' "$retry_sel"
  fi
  printf '=======================================\n'
}

print_restore_summary() {
  if [[ "$1" == "FAILED" ]]; then
    _emit_restore_summary "$1" >&2
  else
    _emit_restore_summary "$1"
  fi
}

# Zero-recompression direct import with strict exit code & batch error validation
had_import_failure=0
for i in "${!file_list[@]}"; do
  relpath=${file_list[i]}
  target_file="${work_dir}/downloads/${i}.lp.gz"
  import_log="${work_dir}/logs/${i}.log"

  echo "Pulling ${relpath}..."
  if ! datasafed pull "/${relpath#/}" "$target_file"; then
    printf 'Cannot read backup archive %q\n' "$relpath" >&2
    file_status[i]="failed"
    file_reason[i]="datasafed pull failed"
    had_import_failure=1
    if [[ "$continue_on_error" != "true" ]]; then
      print_restore_summary "FAILED"
      exit 1
    fi
    continue
  fi

  echo "Importing ${relpath} into InfluxDB cluster..."
  set +e
  influx_query -import -compressed -path="${target_file}" >"$import_log" 2>&1
  rc=$?
  set -e
  cat "$import_log"
  rm -f "$target_file"

  if [[ $rc -ne 0 ]] || grep -qE 'error writing batch|Failed [1-9][0-9]* inserts' "$import_log"; then
    printf 'ERROR: Import failed for %q (exit=%d)\n' "$relpath" "$rc" >&2
    file_status[i]="failed"
    file_reason[i]="exit=${rc}"
    had_import_failure=1
    if [[ "$continue_on_error" != "true" ]]; then
      print_restore_summary "FAILED"
      exit 1
    fi
    continue
  fi
  file_status[i]="succeeded"
done

# Post-restore Schema consistency verification
echo "Verifying target retention policies against expected schema..."
for encoded_db in "${target_dbs[@]}"; do
  decode_archive_name "$encoded_db"
  db_name="$decoded_name"
  verify_tsv="${work_dir}/schemas/verify_${encoded_db}.tsv"
  dump_target_rp_tsv "$db_name" "$verify_tsv"

  for key in "${!expected_rp_specs[@]}"; do
    [[ "$key" == "${encoded_db}/"* ]] || continue
    row_rp=${key#"${encoded_db}/"}
    exp_spec="${expected_rp_specs[$key]}"
    got_spec=$(awk -F'\t' -v rp="$row_rp" '$1 == rp { print $2 "\t" $3 "\t" $4 "\t" $5; exit }' "$verify_tsv")
    if [[ -z "$got_spec" ]] || [[ ( "$existing_db_policy" != "keep" || -z "${pre_existing_db[$encoded_db]:-}" ) && "$got_spec" != "$exp_spec" ]]; then
      decode_archive_name "$row_rp"
      printf 'Post-restore schema verification failed for %q.%q: expected (%s), got (%s)\n' \
        "$db_name" "$decoded_name" "${exp_spec//$'\t'/, }" "${got_spec//$'\t'/, }" >&2
      print_restore_summary "FAILED"
      exit 1
    fi
  done
done

if [[ $had_import_failure -ne 0 ]]; then
  print_restore_summary "FAILED"
  exit 1
fi

print_restore_summary "COMPLETED"
echo "InfluxDB cluster import and schema verification completed successfully."
