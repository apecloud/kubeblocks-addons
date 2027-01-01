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
      # Expand the mock arguments in the child Bash process.
      # shellcheck disable=SC2016
      env -i PATH="$PATH" DP_BACKUP_INFO_FILE="$dir/status" scenario="$1" \
        bash -c '
          sleep() { echo "$1" >> waits; }
          kafkactl() {
            case "$1" in
              get)
                echo query >> calls
                [[ "$*" == "get topics" ]] || return 99
                if [[ "$scenario" == failure ]]; then return 17; fi
                echo "TOPIC PARTITIONS REPLICATION"
                echo "__consumer_offsets 50 3"
                echo ""
                if [[ "$scenario" == normal ]]; then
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
    When run run_backup normal
    The status should be success
    The output should include "backing up orders"
    The contents of file "$dir/calls" should equal "query"
    The contents of file "$dir/topics.txt" should equal "orders 3 2
orders__consumer_offsets 1 1"
    The contents of file "$dir/consumed" should equal "orders
orders__consumer_offsets"
    The file "$dir/data/orders__consumer_offsets.json" should be exist
    The contents of file "$dir/status" should equal '{"totalSize":"42"}'
    The file "$dir/status.exit" should not be exist
  End

  It "saves a zero-size backup when there are only consumer offsets"
    When run run_backup empty
    The status should be success
    The output should include "nothing to backup"
    The contents of file "$dir/calls" should equal "query"
    The contents of file "$dir/status" should equal '{"totalSize":"0"}'
    The file "$dir/status.exit" should not be exist
    The file "$dir/topics.txt" should not be exist
    The file "$dir/consumed" should not be exist
  End

  It "propagates the first listing failure and marks it without sleeping or writing backup data"
    When run run_backup failure
    The status should equal 17
    The output should include "failed with exit code 17"
    The contents of file "$dir/calls" should equal "query"
    The file "$dir/waits" should not be exist
    The file "$dir/status.exit" should be exist
    The file "$dir/status" should not be exist
    The file "$dir/topics.txt" should not be exist
    The file "$dir/consumed" should not be exist
  End
End
