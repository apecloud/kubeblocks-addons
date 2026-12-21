# shellcheck shell=bash
# shellcheck disable=SC2034

# Validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "kafka_server_setup_spec.sh skip cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Kafka Server Setup Script Tests"
  # Load the scripts to be tested and dependencies
  Include ../scripts/kafka-server-setup.sh
  Include $common_library_file

  init() {
    ut_mode="true"
    mock_tls_cert_path="./certs"
    kafka_config_certs_path="./certs"
    kafka_kraft_config_path="./kraft"
    kafka_config_path="./config"
    kafka_cfg_dir="./cfg"
    mkdir -p $mock_tls_cert_path
    mkdir -p $kafka_config_certs_path
    mkdir -p $kafka_kraft_config_path
    mkdir -p $kafka_config_path
    mkdir -p $kafka_cfg_dir
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file;
    rm -fr $mock_tls_cert_path;
    rm -fr $kafka_config_certs_path;
    rm -fr $kafka_kraft_config_path;
    rm -fr $kafka_config_path;
    rm -fr $kafka_cfg_dir;
  }
  AfterAll 'cleanup'

  un_setup() {
    # Reset environment variables before each test
    unset TLS_ENABLED
    unset TLS_CERT_PATH
    unset SERVER_PROP_PATH
    unset SERVER_PROP_FILE
    unset KAFKA_CFG_PROCESS_ROLES
    unset BROKER_ADVERTISED_PORT
    unset MY_POD_NAME
    unset POD_FQDN_LIST
    unset CONTROLLER_POD_NAME_LIST
    unset KB_HOST_IP
    unset BROKER_MIN_NODE_ID
    unset KAFKA_KRAFT_CLUSTER_ID
    unset KB_KAFKA_BROKER_HEAP
    unset KB_KAFKA_CONTROLLER_HEAP
    unset KAFKA_CFG_METADATA_LOG_DIR
    unset KAFKA_CFG_CONTROLLER_QUORUM_VOTERS POD_NAME_LIST COMPONENT_NAME
  }

  BeforeEach "un_setup"

  Describe "set_tls_configuration_if_needed()"
    It "skips TLS configuration if tls is not enabled"
      When run set_tls_configuration_if_needed
      The output should include "tls is not enabled, skipping TLS configuration"
      The status should be success
    End

    It "returns error if TLS_CERT_PATH is set but PEM files are missing"
      TLS_ENABLED="true"
      TLS_CERT_PATH="$mock_tls_cert_path"
      When run set_tls_configuration_if_needed
      The stderr should include "[tls]Couldn't find the expected PEM files! They are mandatory when encryption via TLS is enabled."
      The stdout should include "KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,INTERNAL:PLAINTEXT,CLIENT:SSL"
      The status should be failure
    End

    It "successfully sets TLS configuration when all required variables are set"
      openssl() { :; }

      TLS_ENABLED="true"
      TLS_CERT_PATH="$mock_tls_cert_path"
      # Create mock PEM files for testing
      mkdir -p $mock_tls_cert_path
      touch $mock_tls_cert_path/ca.crt
      touch $mock_tls_cert_path/tls.crt
      touch $mock_tls_cert_path/tls.key
      When run set_tls_configuration_if_needed
      The output should include "[tls]KAFKA_TLS_TRUSTSTORE_FILE=$mock_tls_cert_path/kafka.truststore.pem"
      The stderr should be blank
      The status should be success
    End

    It "fails if TLS_CERT_PATH is set but ca.crt is missing"
      rm -f $mock_tls_cert_path/ca.crt
      TLS_ENABLED="true"
      TLS_CERT_PATH="$mock_tls_cert_path"
      mkdir -p $mock_tls_cert_path
      touch $mock_tls_cert_path/tls.crt
      touch $mock_tls_cert_path/tls.key
      When run set_tls_configuration_if_needed
      The stderr should include "[tls]PEM_CA not provided, and auth.tls.pemChainIncluded was not true."
      The stdout should include "KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,INTERNAL:PLAINTEXT,CLIENT:SSL"
      The status should be failure
    End
  End

  Describe "convert_server_properties_to_env_var()"
    It "skips conversion if the server properties file does not exist"
      SERVER_PROP_FILE="non_existent_file.properties"
      When run convert_server_properties_to_env_var
      The status should be success
    End

    It "successfully converts properties to environment variables"
      SERVER_PROP_FILE="$kafka_config_path/server.properties"
      echo -e "broker.id=0\nlisteners=PLAINTEXT://:9092\n" > "$SERVER_PROP_FILE"
      When run convert_server_properties_to_env_var
      The output should include "[cfg]export KAFKA_CFG_BROKER_ID=0"
      The output should include "[cfg]export KAFKA_CFG_LISTENERS=PLAINTEXT://:9092"
      The status should be success
    End

    It "handles properties with no value gracefully"
      SERVER_PROP_FILE="$kafka_config_path/server.properties"
      echo -e "broker.id=0\nlisteners=\n" > "$SERVER_PROP_FILE"
      When run convert_server_properties_to_env_var
      The output should include "line 'listeners' has no value; skipped"
      The status should be success
    End

    It "ignores commented lines"
      SERVER_PROP_FILE="$kafka_config_path/server.properties"
      echo -e "# This is a comment\nbroker.id=0\n# listeners=PLAINTEXT://:9092\n" > "$SERVER_PROP_FILE"
      When run convert_server_properties_to_env_var
      The output should include "[cfg]export KAFKA_CFG_BROKER_ID=0"
      The output should not include "listeners"
      The status should be success
    End
  End

  Describe "generate_kraft_cluster_id()"
    It "sets KAFKA_KRAFT_CLUSTER_ID if provided"
      KAFKA_KRAFT_CLUSTER_ID="my-cluster-id"
      When run generate_kraft_cluster_id
      The output should include "KAFKA_KRAFT_CLUSTER_ID=my-cluster-id"
      The status should be success
    End

    It "truncates KAFKA_KRAFT_CLUSTER_ID to 22 characters if too long"
      KAFKA_KRAFT_CLUSTER_ID="this-is-a-very-long-cluster-id-that-exceeds-length"
      When run generate_kraft_cluster_id
      The output should include "export KAFKA_KRAFT_CLUSTER_ID=this-is-a-very-long-cl"
      The status should be success
    End

    It "does not set KAFKA_KRAFT_CLUSTER_ID if not provided"
      When run generate_kraft_cluster_id
      The output should not include "KAFKA_KRAFT_CLUSTER_ID"
      The status should be success
    End
  End

  Describe "combined KRaft voters"
    setup_combined_metadata() {
      KAFKA_CFG_PROCESS_ROLES="broker,controller"
      KAFKA_CFG_METADATA_LOG_DIR=$(mktemp -d "$kafka_cfg_dir/metadata.XXXXXX")
      mkdir -p "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0"
      quorum_state="$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state"
      stored_state='{"currentVoters":[{"voterId":0},{"voterId":1},{"voterId":2}],"data_version":0}'
      echo "$stored_state" > "$quorum_state"
    }
    BeforeEach setup_combined_metadata

    Describe "set_cfg_metadata()"
      setup_combined_pods() {
        COMPONENT_NAME="kafka-combine"
        MY_POD_NAME="kafka-combine-1"
        POD_NAME_LIST="kafka-combine-0,kafka-combine-1"
        POD_FQDN_LIST="kafka-combine-0.kafka.svc,kafka-combine-1.kafka.svc"
      }
      BeforeEach setup_combined_pods

      It "stops startup when the generated voter list has lost a member"
        When run set_cfg_metadata
        The status should be failure
        The stdout should not include "Removing quorum-state"
        The stderr should include "voter set mismatch: configured [0,1] vs quorum-state currentVoters [0,1,2]"
        The contents of file "$quorum_state" should equal "$stored_state"
      End

      It "preserves quorum-state and listeners when generated voters match in a different order"
        POD_NAME_LIST+=",kafka-combine-2"
        POD_FQDN_LIST+=",kafka-combine-2.kafka.svc"
        stored_state='{"currentVoters":[{"voterId":2},{"voterId":0},{"voterId":1}],"data_version":0}'
        echo "$stored_state" > "$quorum_state"
        When run set_cfg_metadata
        The status should be success
        The output should include "KAFKA_CFG_ADVERTISED_LISTENERS=INTERNAL://kafka-combine-1.kafka.svc:9094"
        The output should include "[guard]combined KRaft voter set matches quorum-state: 0,1,2"
        The output should not include "Removing quorum-state"
        The contents of file "$quorum_state" should equal "$stored_state"
      End
    End

    Describe "check_combined_quorum_voters()"
      setup_voters() {
        KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="0@a:9093,1@b:9093,2@c:9093"
      }
      BeforeEach setup_voters

      It "reports scale-in drift and how to recover"
        KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="1@b:9093,0@a:9093"
        When run check_combined_quorum_voters
        The status should be failure
        The stderr should include "Error: combined KRaft voter set mismatch: configured [1,0] vs quorum-state currentVoters [0,1,2]"
        The stderr should include "spec.cancel: true"
        The stderr should include "spec.componentSpecs[].replicas"
        The stderr should include "Restore the original voter set"
        The stderr should include "offlineInstances"
        The stderr should include "instances"
        The stderr should include "status.lastConfiguration.components"
        The stderr should include "Do not delete quorum-state"
      End

      It "reports scale-out drift"
        KAFKA_CFG_CONTROLLER_QUORUM_VOTERS+=",3@d:9093"
        When run check_combined_quorum_voters
        The status should be failure
        The stderr should include "voter set mismatch: configured [0,1,2,3] vs quorum-state currentVoters [0,1,2]"
        The contents of file "$quorum_state" should equal "$stored_state"
      End

      It "detects a different voter even when the set sizes agree"
        echo '{"data_version":0,"currentVoters":[{"voterId":2},{"voterId":0},{"voterId":3}]}' > "$quorum_state"
        When run check_combined_quorum_voters
        The status should be failure
        The stderr should include "voter set mismatch: configured [0,1,2] vs quorum-state currentVoters [2,0,3]"
      End

      It "compares decimal IDs as sets in multiline JSON"
        echo '{
          "data_version": 0,
          "currentVoters": [ {"voterId": 8}, {"voterId": 0}, {"voterId": 8} ]
        }' > "$quorum_state"
        KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="0@a:9093,08@b:9093,0@a:9093,8@b:9093"
        When run check_combined_quorum_voters
        The status should be success
        The output should include "voter set matches quorum-state"
      End

      Describe "incompatible quorum-state"
        Parameters
          'version 1' '{"data_version":1}'
          'unsupported version with voters' '{"data_version":1,"currentVoters":[{"voterId":0}]}'
          'missing version' '{"currentVoters":[{"voterId":0}]}'
          'missing voters' '{"data_version":0}'
          'empty voters' '{"data_version":0,"currentVoters":[]}'
          'null voters' '{"data_version":0,"currentVoters":null}'
          'no voter IDs' '{"data_version":0,"currentVoters":[{}]}'
        End

        It "skips $1"
          echo "$2" > "$quorum_state"
          When run check_combined_quorum_voters
          The status should be success
          The output should include "[guard]"
          The output should include "skip"
          The contents of file "$quorum_state" should equal "$2"
        End
      End

      Describe "invalid voter configuration"
        Parameters
          'empty configuration' ''
          'non-numeric ID' '0@a:9093,x@b:9093'
          'missing last ID' '0@a:9093,'
        End

        It "skips $1"
          KAFKA_CFG_CONTROLLER_QUORUM_VOTERS="$2"
          When run check_combined_quorum_voters
          The status should be success
          The output should include "skip"
        End
      End

      check_with_errexit() (
        set -e
        check_combined_quorum_voters
        echo "guard completed"
      )

      It "skips an absent quorum-state under set -e"
        rm "$quorum_state"
        When run check_with_errexit
        The status should be success
        The output should include "skip"
        The output should include "guard completed"
        The file "$quorum_state" should not be exist
      End

      It "accepts matching voters under set -e"
        When run check_with_errexit
        The status should be success
        The output should include "voter set matches quorum-state"
        The output should include "guard completed"
      End
    End
  End

  Describe "set_cfg_metadata()"
    It "removes quorum-state file when broker restarts"
      KAFKA_CFG_PROCESS_ROLES="broker"
      KAFKA_CFG_METADATA_LOG_DIR="$kafka_cfg_dir/log"
      mkdir -p "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0"
      touch "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state"
      When run set_cfg_metadata
      The status should be failure
      The output should include "[action]Removing quorum-state file when restart."
      The stderr should include "Failed to get current pod"
    End

    It "sets advertised.listeners for broker role"
      KAFKA_CFG_PROCESS_ROLES="broker"
      MY_POD_NAME="kafka-broker-0"
      KB_HOST_IP="192.168.0.1"
      POD_FQDN_LIST="kafka-broker-0.kafka.svc.cluster.local"
      BROKER_ADVERTISED_PORT="kafka-broker-0:9092"
      BROKER_MIN_NODE_ID=1
      When run set_cfg_metadata
      The output should include "KAFKA_CFG_ADVERTISED_LISTENERS=INTERNAL://kafka-broker-0.kafka.svc.cluster.local:9094,CLIENT://kafka-broker-0.kafka.svc.cluster.local:9092"
      The output should include "Found matching svcName and port for podName 'kafka-broker-0', BROKER_ADVERTISED_PORT: kafka-broker-0:9092. svcName: kafka-broker-0, port: 9092"
      The status should be success
    End

    It "handles errors when advertised service not found"
      KAFKA_CFG_PROCESS_ROLES="broker"
      MY_POD_NAME="kafka-broker-0"
      POD_FQDN_LIST="kafka-broker-0.kafka.svc.cluster.local"
      BROKER_ADVERTISED_PORT="kafka-broker-1:9092"
      When run set_cfg_metadata
      The stderr should include "Error: No matching svcName and port found for podName 'kafka-broker-0'"
      The stderr should include "Error: Failed to parse advertised svc from BROKER_ADVERTISED_PORT"
      The stdout should include "find svc_name:kafka-broker-1,port:9092,svc_name_ordinal:1"
      The status should be failure
    End

    It "handles errors when advertised service is found"
      KAFKA_CFG_PROCESS_ROLES="broker"
      MY_POD_NAME="kafka-broker-0"
      MY_POD_HOST_IP="127.0.0.2"
      POD_FQDN_LIST="kafka-broker-0.kafka.svc.cluster.local"
      BROKER_ADVERTISED_PORT="kafka-broker-0:39092"
      BROKER_MIN_NODE_ID=1
      When run set_cfg_metadata
      The output should include "KAFKA_CFG_ADVERTISED_LISTENERS=INTERNAL://kafka-broker-0.kafka.svc.cluster.local:9094,CLIENT://127.0.0.2:39092"
      The status should be success
    End
  End
End