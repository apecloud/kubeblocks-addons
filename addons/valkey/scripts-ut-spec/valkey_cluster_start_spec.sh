# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey cluster config template contract"
  cluster_tpl="../config/valkey-cluster-config.tpl"

  It "enables cluster mode with nodes.conf on the data volume"
    When call grep -E "^cluster-enabled yes|^cluster-config-file /data/nodes.conf" "${cluster_tpl}"
    The status should be success
    The stdout should include "cluster-enabled yes"
    The stdout should include "cluster-config-file /data/nodes.conf"
  End

  It "requires full slot coverage (fail loudly on missing slots)"
    When call grep -E "^cluster-require-full-coverage yes" "${cluster_tpl}"
    The status should be success
    The stdout should include "cluster-require-full-coverage"
  End

  It "carries no replicaof directive (cluster manages intra-shard replication)"
    When call grep -iE "^replicaof|^slaveof" "${cluster_tpl}"
    The status should be failure
  End

  It "keeps the database-safe eviction default (noeviction)"
    When call grep -E "^maxmemory-policy noeviction$" "${cluster_tpl}"
    The status should be success
    The stdout should include "noeviction"
  End
End

Describe "server-start.sh behavior"
  Include ../cluster-scripts/server-start.sh

  setup_env() {
    start_tmp=$(mktemp -d "${TMPDIR:-/tmp}/valkey-cluster-start.XXXXXX")
    start_tmp=$(cd -P "${start_tmp}" && pwd -P)
    export CURRENT_POD_NAME="vk-shard-a1x-0"
    export CURRENT_POD_IP="10.0.0.11"
    export CURRENT_SHARD_POD_FQDN_LIST="vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local,vk-shard-a1x-1.vk-shard-a1x-headless.ns.svc.cluster.local"
    export SERVICE_PORT="6379"
    export VALKEY_DATA_DIR="${start_tmp}/data"
    mkdir -p "${VALKEY_DATA_DIR}"
    unset CLUSTER_BUS_PORT
    export VALKEY_DEFAULT_PASSWORD="example"
  }
  cleanup() {
    rm -rf "${start_tmp:-}"
    unset CURRENT_POD_NAME CURRENT_POD_IP CURRENT_SHARD_POD_FQDN_LIST SERVICE_PORT CLUSTER_BUS_PORT VALKEY_DEFAULT_PASSWORD VALKEY_DATA_DIR
  }
  Before "setup_env"
  After "cleanup"

  Describe "validate_required_env()"
    It "fails fast listing every missing required variable"
      unset CURRENT_POD_IP CURRENT_SHARD_POD_FQDN_LIST VALKEY_DATA_DIR
      When call validate_required_env
      The status should be failure
      The stderr should include "CURRENT_POD_IP"
      The stderr should include "CURRENT_SHARD_POD_FQDN_LIST"
      The stderr should include "VALKEY_DATA_DIR"
      The stderr should include "refusing to start"
    End

    It "refuses to start without the shared credential"
      unset VALKEY_DEFAULT_PASSWORD
      When call validate_required_env
      The status should be failure
      The stderr should include "VALKEY_DEFAULT_PASSWORD"
    End

    It "rejects a non-numeric SERVICE_PORT"
      export SERVICE_PORT="not-a-port"
      When call validate_required_env
      The status should be failure
      The stderr should include "SERVICE_PORT must be an integer in 1..65535"
    End

    It "passes with the full contract inputs"
      When call validate_required_env
      The status should be success
    End

    It "rejects a data directory at the filesystem root"
      export VALKEY_DATA_DIR="/"
      When call validate_required_env
      The status should be failure
      The stderr should include "must not be the filesystem root"
    End

    It "rejects dot segments in the data path"
      mkdir -p "${start_tmp}/other"
      export VALKEY_DATA_DIR="${start_tmp}/data/../other"
      When call validate_required_env
      The status should be failure
      The stderr should include "canonical path"
    End

    It "rejects a symlinked data path"
      mkdir -p "${start_tmp}/real-data"
      ln -s "${start_tmp}/real-data" "${start_tmp}/linked-data"
      export VALKEY_DATA_DIR="${start_tmp}/linked-data"
      When call validate_required_env
      The status should be failure
      The stderr should include "canonical path"
    End

    It "rejects SERVICE_PORT=0 (out of 1..65535)"
      export SERVICE_PORT="0"
      When call validate_required_env
      The status should be failure
      The stderr should include "must be an integer in 1..65535"
    End

    It "rejects a non-numeric CLUSTER_BUS_PORT"
      export CLUSTER_BUS_PORT="abc"
      When call validate_required_env
      The status should be failure
      The stderr should include "CLUSTER_BUS_PORT must be an integer in 1..65535"
    End

    It "rejects CLUSTER_BUS_PORT above 65535"
      export CLUSTER_BUS_PORT="70000"
      When call validate_required_env
      The status should be failure
      The stderr should include "1..65535"
    End
  End

  Describe "resolve_self_fqdn()"
    It "resolves this pod's FQDN from the KB-provided shard list"
      When call resolve_self_fqdn
      The status should be success
      The stdout should equal "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local"
    End

    It "fails when the pod is absent from the shard list (no guessing)"
      export CURRENT_POD_NAME="vk-shard-zzz-9"
      When call resolve_self_fqdn
      The status should be failure
      The stderr should include "not found in CURRENT_SHARD_POD_FQDN_LIST"
    End
  End

  Describe "build_cluster_conf()"
    conf_setup() {
      tmpdir=$(mktemp -d)
      export VALKEY_CONF_DIR="${tmpdir}/etc-valkey"
      export VALKEY_ACL_FILE="${tmpdir}/data/users.acl"
      mkdir -p "${tmpdir}/data"
    }
    conf_cleanup() {
      rm -rf "${tmpdir}"
      unset VALKEY_CONF_DIR VALKEY_ACL_FILE
    }
    Before "conf_setup"
    After "conf_cleanup"

    It "recreates only one default ACL line across restarts"
      build_cluster_conf node.test >/dev/null
      build_cluster_conf node.test >/dev/null
      When call grep -c "^user default " "$VALKEY_ACL_FILE"
      The status should be success
      The stdout should eq "1"
    End

    It "renders the announce trio and derives the bus port from SERVICE_PORT"
      conf_file=$(build_cluster_conf "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local")
      When call cat "${conf_file}"
      The status should be success
      The stdout should include "include /etc/conf/valkey.conf"
      The stdout should include "port 6379"
      The stdout should include "cluster-port 16379"
      The stdout should include "cluster-announce-ip 10.0.0.11"
      The stdout should include "cluster-announce-hostname vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local"
      The stdout should include "cluster-preferred-endpoint-type hostname"
    End

    It "materializes the per-node ACL file and master auth when a password is set"
      export VALKEY_DEFAULT_PASSWORD="s3cret"
      conf_file=$(build_cluster_conf "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local")
      When call cat "${conf_file}"
      The status should be success
      The stdout should include "aclfile ${VALKEY_ACL_FILE}"
      The stdout should include "masteruser default"
      The stdout should not include "protected-mode no"
      The file "${VALKEY_ACL_FILE}" should be exist
      The contents of file "${VALKEY_ACL_FILE}" should include "user default on #"
    End
  End
End
