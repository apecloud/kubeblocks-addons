# shellcheck shell=bash

Describe "Kafka topic backup"
  setup() {
    dir=$(mktemp -d)
  }
  cleanup() { rm -rf "$dir"; }
  BeforeEach setup
  AfterEach cleanup

  # Like the ActionSet, run common.sh and backup.sh in a single Bash process.
  # The command substitutions run in subshells, so keep call counts in files.
  run_backup() {
    local script
    script=$(cat ../dataprotection/common.sh ../dataprotection/backup.sh)
    (
      cd "$dir" || exit 1
      env -i PATH="$PATH" DP_BACKUP_INFO_FILE="$dir/status" \
        KAFKA_BACKUP_TOPIC_DISCOVERY_RETRIES="$1" failures="$2" empty="$3" \
        bash -c '
          sleep() { echo "$1" >> waits; }
          kafkactl() {
            case "$1" in
              get)
                echo query >> calls
                if (( $(wc -l < calls) <= failures )); then return 17; fi
                if [[ "$*" == *compact* ]]; then
                  printf '%s\n' __consumer_offsets orders orders__consumer_offsets
                  return
                fi
                echo "TOPIC PARTITIONS REPLICATION"
                echo "__consumer_offsets 50 3"
                if [[ "$empty" != yes ]]; then
                  echo "orders 3 2"
                  echo "orders__consumer_offsets 1 1"
                fi ;;
              consume) echo "$2" >> consumed; echo "{}" ;;
              *) return 99 ;;
            esac
          }
          datasafed() {
            case "$1" in
              push) cat > "$3" ;;
              stat) echo "TotalSize 42" ;;
              *) return 98 ;;
            esac
          }
          mkdir data
        '"$script"
    )
  }

  It "uses one listing for the manifest and payloads and excludes only the exact offsets topic"
    When run run_backup 3 0 no
    The status should be success
    The output should include "backing up orders"
    The contents of file "$dir/calls" should equal "query"
    The contents of file "$dir/topics.txt" should equal "orders 3 2
orders__consumer_offsets 1 1"
    The contents of file "$dir/consumed" should equal "orders
orders__consumer_offsets"
    The file "$dir/data/orders__consumer_offsets.json" should be exist
  End

  It "saves a zero-size backup when there are only consumer offsets"
    When run run_backup 3 0 yes
    The status should be success
    The output should include "nothing to backup"
    The contents of file "$dir/status" should equal '{"totalSize":"0"}'
    The file "$dir/topics.txt" should not be exist
    The file "$dir/consumed" should not be exist
  End

  It "recovers on the last allowed attempt without querying again"
    When run run_backup 3 2 no
    The status should be success
    The output should include "backing up orders"
    The contents of file "$dir/calls" should equal "query
query
query"
    The contents of file "$dir/waits" should equal "5
5"
    The contents of file "$dir/status" should equal '{"totalSize":"42"}'
    The file "$dir/status.exit" should not be exist
  End

  It "preserves the last failure and marker without writing a successful backup"
    When run run_backup 2 5 no
    The status should equal 17
    The output should include "failed with exit code 17"
    The contents of file "$dir/calls" should equal "query
query"
    The contents of file "$dir/waits" should equal "5"
    The file "$dir/status.exit" should be exist
    The file "$dir/status" should not be exist
    The file "$dir/topics.txt" should not be exist
    The file "$dir/consumed" should not be exist
  End

  It "rejects an invalid retry limit before querying"
    When run run_backup 0 0 no
    The status should be failure
    The output should include "failed with exit code"
    The stderr should include "KAFKA_BACKUP_TOPIC_DISCOVERY_RETRIES"
    The file "$dir/status.exit" should be exist
    The file "$dir/calls" should not be exist
  End
End
