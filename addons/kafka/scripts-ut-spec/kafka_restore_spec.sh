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
                if [[ $scenario == exists && $3 == payments ]]; then
                  echo "failed to create topic: kafka server: Topic with this name already exists" >&2
                  return 1
                fi
                if [[ $scenario == create_failure ]]; then
                  echo "failed to create topic: replication factor larger than available brokers" >&2
                  return 1
                fi ;;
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
    The output should include "restoring payments"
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

  It "fails on an existing topic without producing into it"
    When run run_restore exists
    The status should be failure
    The error should include "already exists"
    The output should include "restoring payments"
    The contents of file "$dir/produced" should equal "orders"
  End

  It "fails on other create errors without producing"
    When run run_restore create_failure
    The status should be failure
    The output should include "restoring orders"
    The error should include "replication factor"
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
