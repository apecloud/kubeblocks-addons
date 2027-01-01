# shellcheck shell=bash

Describe "Kafka topic restore"
  setup() {
    dir=$(mktemp -d)
  }
  cleanup() { rm -rf "$dir"; }
  BeforeEach setup
  AfterEach cleanup

  # Run both scripts in one Bash process as the ActionSet does.
  # Mocks record calls in files because pipelines run in subshells.
  run_restore() {
    local script
    script=$(cat ../dataprotection/common.sh ../dataprotection/restore.sh)
    (
      cd "$dir" || exit 1
      # Expand the mock arguments in the child Bash process.
      # shellcheck disable=SC2016
      env -i PATH="$PATH" scenario="$1" \
        bash -c '
          sleep() { echo "sleep $*" >> sleeps; }
          datasafed() {
            echo "datasafed $*" >> calls
            case "$1 $2" in
              "list topics.txt")
                [[ $scenario == list_failure ]] && return 21
                [[ $scenario == empty ]] || echo topics.txt ;;
              "pull topics.txt")
                case "$scenario" in
                  pull_failure) return 22 ;;
                  malformed_extra) printf "orders 3 2\npayments 6 3 x\n" ;;
                  malformed_number) printf "orders 3 2\npayments six 3\n" ;;
                  malformed_name) printf "orders 3 2\n../etc 1 1\n" ;;
                  blank_only) printf "\n\n" ;;
                  *) printf "orders 3 2\npayments 6 3\n" ;;
                esac ;;
              "pull data/"*) echo "{\"key\":\"k\",\"value\":\"v\"}" ;;
              *) return 98 ;;
            esac
          }
          kafkactl() {
            echo "kafkactl $*" >> calls
            case "$1 $2" in
              "create topic")
                if [[ $scenario == exists_* && $3 == payments ]]; then
                  echo "failed to create topic: kafka server: Topic with this name already exists" >&2
                  return 1
                fi
                if [[ $scenario == create_failure ]]; then
                  echo "failed to create topic: replication factor larger than available brokers" >&2
                  return 23
                fi
                if [[ $3 == orders ]]; then echo "topic created: $3"; fi ;;
              "describe topic")
                echo query >> "queries-$3"
                local attempt count=3 i row="0 0 true 1"
                attempt=$(grep -c query "queries-$3")
                if [[ $3 == orders ]]; then
                  printf "CONFIG VALUE\nretention.ms 60000\n\n"
                else
                  count=6
                  case "$scenario:$attempt" in
                    delayed:1|exists_delayed:1) echo "topic does not exist" >&2; return 1 ;;
                    delayed:2|exists_delayed:2|timeout:*) row="0 0 true none" ;;
                    delayed:3|exists_delayed:3) row="0 -1 false 1" ;;
                    exists_messages:*) row="0 5 false 1" ;;
                    exists_expired:*) row="5 5 true 1" ;;
                    exists_mismatch:*) count=5 ;;
                  esac
                fi
                echo "PARTITION OLDEST_OFFSET NEWEST_OFFSET EMPTY LEADER REPLICAS IN_SYNC_REPLICAS"
                for ((i = 0; i < count - 1; i++)); do
                  echo "$i 0 0 true 1 1,2 1,2"
                done
                echo "$i $row 1,2 1,2" ;;
              "produce "*) cat > /dev/null; echo "$2" >> produced ;;
              *) return 99 ;;
            esac
          }
        '"$script"
    )
  }

  It "creates and restores every topic in the manifest"
    When run run_restore normal
    The status should be success
    The output should include "topic created: orders"
    The output should include "restoring payments"
    The contents of file "$dir/queries-orders" should equal "query"
    The contents of file "$dir/queries-payments" should equal "query"
    The file "$dir/sleeps" should not be exist
    The contents of file "$dir/produced" should equal "orders
payments"
    The contents of file "$dir/calls" should include "kafkactl create topic orders --partitions 3 --replication-factor 2"
    The contents of file "$dir/calls" should include "kafkactl create topic payments --partitions 6 --replication-factor 3"
    The contents of file "$dir/calls" should include "datasafed pull data/orders.json -"
    The contents of file "$dir/calls" should include "datasafed pull data/payments.json -"
    The contents of file "$dir/calls" should include "kafkactl produce orders --input-format=json"
    The contents of file "$dir/calls" should include "kafkactl produce payments --input-format=json"
  End

  It "does nothing for an empty backup"
    When run run_restore empty
    The status should be success
    The output should include "restore from an empty backup"
    The contents of file "$dir/calls" should not include "kafkactl"
  End

  It "does nothing when topics.txt has only blank lines"
    When run run_restore blank_only
    The status should be success
    The output should include "getting topics"
    The contents of file "$dir/calls" should not include "kafkactl"
  End

  It "reuses an existing empty topic as soon as all partitions are ready"
    When run run_restore exists_empty
    The status should be success
    The output should include "reusing existing empty topic payments"
    The contents of file "$dir/queries-payments" should equal "query"
    The file "$dir/sleeps" should not be exist
    The contents of file "$dir/produced" should equal "orders
payments"
  End

  Context "when visibility, leader and offset converge in turn"
    Parameters
      delayed
      exists_delayed
    End
    It "waits before producing ($1)"
      When run run_restore "$1"
      The status should be success
      The output should include "restoring payments"
      The lines of contents of file "$dir/queries-payments" should eq 4
      The contents of file "$dir/sleeps" should equal "sleep 1
sleep 1
sleep 1"
      The contents of file "$dir/produced" should equal "orders
payments"
    End
  End

  Context "when a leader is missing or the partition count differs"
    Parameters
      timeout
      exists_mismatch
    End
    It "stops after 30 attempts without producing to payments ($1)"
      When run run_restore "$1"
      The status should equal 1
      The output should include "restoring payments"
      The error should include "timed out waiting for topic payments to reach 6 ready partitions"
      The lines of contents of file "$dir/queries-payments" should eq 30
      The lines of contents of file "$dir/sleeps" should eq 29
      The contents of file "$dir/produced" should equal "orders"
    End
  End

  Context "when an existing partition has a nonzero newest offset"
    Parameters
      exists_messages
      exists_expired
    End
    It "immediately rejects current or expired messages ($1)"
      When run run_restore "$1"
      The status should equal 1
      The error should include "existing topic payments is not empty"
      The output should include "restoring payments"
      The contents of file "$dir/queries-payments" should equal "query"
      The file "$dir/sleeps" should not be exist
      The contents of file "$dir/produced" should equal "orders"
    End
  End

  It "fails on other create errors without producing"
    When run run_restore create_failure
    The status should equal 23
    The output should include "restoring orders"
    The error should equal "failed to create topic: replication factor larger than available brokers"
    The contents of file "$dir/calls" should not include "kafkactl describe"
    The file "$dir/produced" should not be exist
  End

  It "propagates a datasafed list failure instead of treating it as empty"
    When run run_restore list_failure
    The status should equal 21
    The output should not include "empty backup"
    The contents of file "$dir/calls" should not include "kafkactl"
  End

  It "propagates a topics.txt pull failure"
    When run run_restore pull_failure
    The status should equal 22
    The output should include "getting topics"
    The contents of file "$dir/calls" should not include "kafkactl"
  End

  Parameters
    malformed_extra
    malformed_number
    malformed_name
  End
  It "rejects a malformed manifest ($1) before creating any topic"
    When run run_restore "$1"
    The status should equal 1
    The output should include "invalid topics.txt line:"
    The contents of file "$dir/calls" should not include "kafkactl"
  End
End
