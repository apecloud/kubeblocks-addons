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

for entry in "${entries[@]}"; do
  read -r topic partitions replication <<< "$entry"
  echo "restoring ${topic}..."
  kafkactl create topic "$topic" --partitions "$partitions" --replication-factor "$replication"
  datasafed pull "data/${topic}.json" - | kafkactl produce "$topic" --input-format=json
done
