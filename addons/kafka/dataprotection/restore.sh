#!/bin/bash

echo "getting topics..."
# Separate assignments let set -e propagate datasafed failures.
backup_manifest=$(datasafed list topics.txt)
if [[ -z $backup_manifest ]]; then
  echo "restore from an empty backup! doing nothing..."
  exit 0
fi
topics_txt=$(datasafed pull topics.txt -)
readarray -t lines <<< "$topics_txt"

# Validate the entire manifest before creating any topic.
entries=()
for line in "${lines[@]}"; do
  read -r topic partitions replication extra <<< "$line"
  [[ -z $topic ]] && continue
  if [[ -n $extra || ! $topic =~ ^[A-Za-z0-9._-]+$ ||
        ! $partitions =~ ^[1-9][0-9]*$ || ! $replication =~ ^[1-9][0-9]*$ ]]; then
    echo "invalid topics.txt line: ${line}"
    exit 1
  fi
  entries+=("$topic $partitions $replication")
done

wait_topic_ready() {
  local topic=$1
  local expected_partitions=$2
  local require_empty=${3:-0}
  local attempt desc awk_rc

  for ((attempt = 1; attempt <= 30; attempt++)); do
    if desc=$(kafkactl describe topic "$topic" 2>/dev/null); then
      awk_rc=0
      awk -v expected="$expected_partitions" -v require_empty="$require_empty" '
        !in_table {
          if ($1 == "PARTITION" && $2 == "OLDEST_OFFSET" && $3 == "NEWEST_OFFSET" && $5 == "LEADER") {
            in_table = 1
          }
          next
        }
        NF > 0 {
          count++
          if (NF < 5 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $5 == "none") {
            not_ready = 1
            next
          }
          if (require_empty == 1 && $3 !~ /^0+$/) {
            non_empty = 1
          }
        }
        END {
          if (non_empty) exit 2
          if (!in_table || not_ready || count != (expected + 0)) exit 1
          exit 0
        }
      ' <<< "$desc" || awk_rc=$?
      if [[ $awk_rc -eq 0 ]]; then
        return 0
      elif [[ $awk_rc -eq 2 ]]; then
        echo "existing topic ${topic} is not empty" >&2
        return 1
      fi
    fi
    if [[ $attempt -lt 30 ]]; then
      sleep 1
    fi
  done

  echo "timed out waiting for topic ${topic} to reach ${expected_partitions} ready partitions" >&2
  return 1
}

for entry in "${entries[@]}"; do
  read -r topic partitions replication <<< "$entry"
  echo "restoring ${topic}..."
  create_rc=0
  create_out=$(kafkactl create topic "$topic" --partitions "$partitions" --replication-factor "$replication" 2>&1) || create_rc=$?
  if [[ $create_rc -eq 0 ]]; then
    if [[ -n $create_out ]]; then
      printf '%s\n' "$create_out"
    fi
    wait_topic_ready "$topic" "$partitions" 0 || exit 1
  elif [[ $create_out == *"Topic with this name already exists"* ]]; then
    wait_topic_ready "$topic" "$partitions" 1 || exit 1
    echo "reusing existing empty topic ${topic}..."
  else
    if [[ -n $create_out ]]; then
      printf '%s\n' "$create_out" >&2
    fi
    exit "$create_rc"
  fi
  datasafed pull "data/${topic}.json" - | kafkactl produce "$topic" --input-format=json
done
