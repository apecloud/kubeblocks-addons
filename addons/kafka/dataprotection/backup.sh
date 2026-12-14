#!/bin/bash

# if the script exits with a non-zero exit code, touch a file to indicate that the backup failed,
# the sync progress container will check this file and exit if it exists
function handle_exit() {
  exit_code=$?
  if [ $exit_code -ne 0 ]; then
    echo "failed with exit code $exit_code"
    touch "${DP_BACKUP_INFO_FILE}.exit"
    exit $exit_code
  fi
}

trap handle_exit EXIT

# topics.txt format is like:
# (topic name)             (partitions)   (replication factor)
# topic1                   1              1
# topic2                   1              1
#
# Ignore only the internal offsets topic. Use the same successful listing
# for both the manifest and the topics whose messages we consume.
echo "getting topics..."
topic_retries="${KAFKA_BACKUP_TOPIC_DISCOVERY_RETRIES:-12}"
if [[ ! "$topic_retries" =~ ^[1-9][0-9]*$ ]]; then
  echo "KAFKA_BACKUP_TOPIC_DISCOVERY_RETRIES must be a positive integer" >&2
  exit 1
fi
for ((attempt = 1; ; attempt++)); do
  if topic_table=$(kafkactl get topics); then
    break
  else
    rc=$?
    echo "kafkactl get topics failed attempt=${attempt}/${topic_retries} rc=${rc}"
    if (( attempt >= topic_retries )); then
      exit "$rc"
    fi
    sleep 5
  fi
done

topic_list=$(awk 'NR > 1 && NF && $1 != "__consumer_offsets" {print $1, $2, $3}' <<< "$topic_table")
if [[ -z $topic_list ]]; then
  echo "nothing to backup"
  DP_save_backup_status_info 0
  exit 0
fi
printf '%s\n' "$topic_list" | datasafed push - topics.txt
readarray -t entries <<< "$topic_list"

for entry in "${entries[@]}"; do
  topic=${entry%% *}
  echo "backing up ${topic}..."
  kafkactl consume "${topic}" --from-beginning --print-keys --print-timestamps --exit --print-headers -o json-raw | datasafed push - "data/${topic}.json"
done

# use datasafed to get backup size
# if we do not write into $DP_BACKUP_INFO_FILE, the backup job will stuck
TOTAL_SIZE=$(datasafed stat / | grep TotalSize | awk '{print $2}')
DP_save_backup_status_info "$TOTAL_SIZE"
