# shellcheck shell=bash

Describe "Kafka custom operations"
  # Run the actual Job body at the top level so an invalid return is observable.
  run_op() {
    local body
    body=$(sed -n '/^ *set -e$/,$p' "../templates/opsdefinitions/$1.yaml" |
      sed 's|/opt/bitnami/kafka/bin/kafka-[a-z]*\.sh|mock_cli|g')
    env -i PATH="$PATH" KB_COMP_REPLICAS="$2" KB_CLUSTER_COMP_NAME=demo-broker \
      KB_COMP_HEADLESS_SVC_NAME=demo-broker-headless KB_COMP_SVC_PORT_BROKER="$3" \
      type="$4" topic=orders status="$5" bash -c '
        mock_cli() { printf "called %s\n" "$*"; return "$status"; }
      '"$body"
  }

  Describe "bootstrap addresses"
    Parameters
      topic
      quota
      useracl
    End

    It "uses the Ops replica count and headless Pod addresses in $1"
      When run run_op "$1" 2 "" create 0
      The status should be success
      The output should include "called --bootstrap-server demo-broker-0.demo-broker-headless:9092,demo-broker-1.demo-broker-headless:9092 "
    End

    It "respects a supplied client port in $1"
      When run run_op "$1" 1 19092 create 0
      The status should be success
      The output should include "called --bootstrap-server demo-broker-0.demo-broker-headless:19092 "
    End

    It "rejects an empty replica count before calling the CLI in $1"
      When run run_op "$1" "" "" create 0
      The status should be failure
      The stderr should include "KB_COMP_REPLICAS"
      The output should be blank
    End

    It "rejects zero replicas in $1"
      When run run_op "$1" 0 "" create 0
      The status should be failure
      The stderr should include "KB_COMP_REPLICAS"
      The output should be blank
    End
  End

  It "exits successfully after deletion"
    When run run_op topic 1 "" delete 0
    The status should be success
    The output should include "--topic orders --delete"
    The output should not include "--if-exists"
  End

  It "propagates deletion failure"
    When run run_op topic 1 "" delete 23
    The status should equal 23
    The output should include "--topic orders --delete"
  End
End
