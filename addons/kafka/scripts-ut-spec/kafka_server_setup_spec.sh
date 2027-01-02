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
    unset KB_KAFKA_BROKER_MEMORY_LIMIT_MIB KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB KAFKA_HEAP_OPTS
    unset KB_KAFKA_BROKER_HEAP
    unset KB_KAFKA_CONTROLLER_HEAP
    unset KAFKA_CFG_METADATA_LOG_DIR
  }

  BeforeEach "un_setup"

  Describe "set_jvm_configuration()"
    check_heap() {
      local __SOURCED__="../scripts/$1"
      source "$__SOURCED__"
      set_jvm_configuration
      printenv KAFKA_HEAP_OPTS
    }

    Describe "automatic heap"
      Parameters:dynamic
        for script in kafka-server-setup.sh kafka-27-server-setup.sh; do
          %data "$script" 477 238
          %data "$script" 512 256
          %data "$script" 954 477
          %data "$script" 1024 512
          %data "$script" 2048 1024
          %data "$script" 4096 2048
          %data "$script" 8192 4096
          %data "$script" 12288 6144
          %data "$script" 16384 6144
          %data "$script" 32768 6144
        done
      End

      It "$1 sets Xmx to ${3}m for a $2 MiB limit"
        KB_KAFKA_BROKER_MEMORY_LIMIT_MIB=$2
        expected="-XshowSettings:vm -Xmx${3}m -Ddepth=64"
        When run check_heap "$1"
        The line 1 should equal "[jvm][KB_KAFKA_BROKER_MEMORY_LIMIT_MIB]export KAFKA_HEAP_OPTS=$expected"
        The line 2 should equal "$expected"
      End
    End

    Describe "fallback"
      Parameters:matrix
        kafka-server-setup.sh kafka-27-server-setup.sh
        0 1 invalid -1 ''
      End

      It "$1 keeps the fallback for limit '$2'"
        KB_KAFKA_BROKER_MEMORY_LIMIT_MIB=$2
        export KAFKA_HEAP_OPTS="-XX:MaxRAMPercentage=50"
        When run check_heap "$1"
        The output should equal "-XX:MaxRAMPercentage=50"
      End
    End

    Describe "existing heap options"
      Parameters:value kafka-server-setup.sh kafka-27-server-setup.sh

      It "$1 respects explicit broker heap options"
        KB_KAFKA_BROKER_HEAP="-Xms2g -Xmx2g"
        KB_KAFKA_BROKER_MEMORY_LIMIT_MIB=1024
        When run check_heap "$1"
        The line 2 should equal "$KB_KAFKA_BROKER_HEAP"
      End

      It "$1 preserves the existing heap without a memory limit"
        export KAFKA_HEAP_OPTS="-XX:MaxRAMPercentage=100"
        When run check_heap "$1"
        The output should equal "-XX:MaxRAMPercentage=100"
      End

      It "$1 ignores the legacy memory variable"
        KB_KAFKA_CONTAINER_MEMORY_LIMIT_MIB=1024
        export KAFKA_HEAP_OPTS="-XX:MaxRAMPercentage=75"
        When run check_heap "$1"
        The output should equal "-XX:MaxRAMPercentage=75"
      End
    End
  End

  It "keeps the controller heap without a broker memory limit"
    KAFKA_CFG_PROCESS_ROLES="controller"
    KAFKA_HEAP_OPTS="-XX:MaxRAMPercentage=100"
    When call set_jvm_configuration
    The variable KAFKA_HEAP_OPTS should equal "-XX:MaxRAMPercentage=100"
    The output should be blank
  End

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

  Describe "set_cfg_metadata()"
    It "applies explicit controller heap options"
      KAFKA_CFG_PROCESS_ROLES="controller"
      KB_KAFKA_CONTROLLER_HEAP="-Xmx384m"
      When call set_cfg_metadata
      The variable KAFKA_HEAP_OPTS should equal "$KB_KAFKA_CONTROLLER_HEAP"
      The output should include "[jvm][KB_KAFKA_CONTROLLER_HEAP]"
    End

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

    It "keeps quorum-state file when a combined node restarts"
      KAFKA_CFG_PROCESS_ROLES="broker,controller"
      KAFKA_CFG_METADATA_LOG_DIR="$kafka_cfg_dir/log"
      mkdir -p "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0"
      touch "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state"
      When run set_cfg_metadata
      The status should be failure
      The stderr should include "Failed to get current pod"
      The output should not include "Removing quorum-state"
      The file "$KAFKA_CFG_METADATA_LOG_DIR/__cluster_metadata-0/quorum-state" should be exist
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