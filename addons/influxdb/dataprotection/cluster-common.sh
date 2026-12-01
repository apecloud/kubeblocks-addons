#!/usr/bin/env bash

# Never enable shell tracing: DP_DB_PASSWORD is the admin password.
init_cluster_env() {
  set -euo pipefail
  INFLUX_PASSWORD="${DP_DB_PASSWORD:-${INFLUXDB_ADMIN_PASSWORD:-${INFLUXDB_ADMIN_USER_PASSWORD:-}}}"
  : "${DP_DB_HOST:?}" "${INFLUX_PASSWORD:?}" "${DP_BACKUP_BASE_PATH:?}"
  export PATH="${PATH}:${DP_DATASAFED_BIN_PATH:?}"
  export DATASAFED_BACKEND_BASE_PATH="${DP_BACKUP_BASE_PATH}"
  export INFLUX_HOST="${DP_DB_HOST}"
  export INFLUX_PORT="${DP_DB_PORT:-8086}"
  export INFLUX_USER="${DP_DB_USER:-admin}"
  export INFLUX_PASSWORD="${INFLUX_PASSWORD}"
  umask 077
  work_dir=$(mktemp -d)
  trap cleanup EXIT
}

cleanup() {
  local status=${1:-$?}
  if [[ $status -ne 0 && -n ${DP_BACKUP_INFO_FILE:-} ]]; then
    touch "${DP_BACKUP_INFO_FILE}.exit"
  fi
  if [[ -n "${work_dir:-}" ]]; then
    rm -rf "${work_dir}"
  fi
  exit "$status"
}

influx_query() {
  local -a tls_args=()
  if [[ "${TLS_ENABLED:-}" == "true" ]]; then
    tls_args=(-ssl -unsafeSsl)
  fi
  influx -host "$INFLUX_HOST" -port "$INFLUX_PORT" -username "$INFLUX_USER" -password "$INFLUX_PASSWORD" "${tls_args[@]}" "$@"
}

quote_influx_ident() {
  local ident=$1
  ident=${ident//\\/\\\\}
  ident=${ident//\"/\\\"}
  printf '"%s"' "$ident"
}

# Parse RFC 4180 CSV output from SHOW RETENTION POLICIES into NUL-delimited 5-tuples:
# name, duration, shardGroupDuration, replicaN, default.
parse_rp_csv_records() {
  awk '
    NR == 1 && $0 ~ /^name,duration,shardGroupDuration,replicaN,default\r?$/ { next }
    /^[[:space:]]*$/ { next }
    {
      line = $0
      sub(/\r$/, "", line)
      while ((gsub(/"/, "\"", line) % 2) != 0) {
        if ((getline more) <= 0) break
        sub(/\r$/, "", more)
        line = line "\n" more
      }
      n = 0
      i = 1
      len = length(line)
      while (i <= len) {
        ch = substr(line, i, 1)
        val = ""
        if (ch == "\"") {
          i++
          while (i <= len) {
            c = substr(line, i, 1)
            if (c == "\"") {
              if (substr(line, i + 1, 1) == "\"") {
                val = val "\""
                i += 2
              } else {
                i++
                break
              }
            } else {
              val = val c
              i++
            }
          }
          if (i <= len && substr(line, i, 1) == ",") i++
        } else {
          while (i <= len) {
            c = substr(line, i, 1)
            if (c == ",") { i++; break }
            val = val c
            i++
          }
        }
        fields[++n] = val
      }
      if (n == 5) {
        printf "%s%c%s%c%s%c%s%c%s%c", fields[1], 0, fields[2], 0, fields[3], 0, fields[4], 0, fields[5], 0
      }
    }
  '
}

# Write schema.tsv rows (<encoded_db>\t<encoded_rp>\t<duration>\t<shard_group_duration>\t<replica_n>\t<default>)
# from SHOW RETENTION POLICIES CSV input.
write_schema_tsv_from_csv() {
  local database=$1
  local csv_file=$2
  local out_tsv=$3
  local encoded_db rp_name dur shard_dur replica_n is_default encoded_rp
  local count=0
  encoded_db=$(encode_archive_name "$database")
  : > "$out_tsv"
  while IFS= read -r -d '' rp_name \
    && IFS= read -r -d '' dur \
    && IFS= read -r -d '' shard_dur \
    && IFS= read -r -d '' replica_n \
    && IFS= read -r -d '' is_default; do
    encoded_rp=$(encode_archive_name "$rp_name")
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$encoded_db" "$encoded_rp" "$dur" "$shard_dur" "$replica_n" "$is_default" >> "$out_tsv"
    count=$((count + 1))
  done < <(parse_rp_csv_records < "$csv_file")
  [[ $count -gt 0 ]]
}

# Resolve 0-based ordinal of target_pod within comma-separated POD_FQDN_LIST.
get_pod_ordinal() {
  local target_pod=$1
  local ordinal=-1
  local fqdn pod_name
  local -a fqdns=()

  [[ -n "$target_pod" && -n "${POD_FQDN_LIST:-}" ]] || return 1
  IFS=',' read -r -a fqdns <<< "${POD_FQDN_LIST}"
  for fqdn in "${fqdns[@]}"; do
    fqdn="${fqdn//[[:space:]]/}"
    [[ -n "$fqdn" ]] || continue
    ordinal=$((ordinal + 1))
    pod_name="${fqdn%%.*}"
    if [[ "$pod_name" == "$target_pod" ]]; then
      echo "$ordinal"
      return 0
    fi
  done
  return 1
}
