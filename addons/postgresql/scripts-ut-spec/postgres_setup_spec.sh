# shellcheck shell=bash
# shellcheck disable=SC2034

# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "postgres_setup_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

# The unit test needs to rely on the common library functions defined in kblib.
# Therefore, we first dynamically generate the required common library files from the kblib library chart.
common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "PostgreSQL Initialization Script Tests"

  Include ../scripts/postgres-setup.sh
  Include $common_library_file

  cleanup() {
    rm -f $common_library_file
    rm -f ./tmp_patroni.yaml
  }
  AfterAll 'cleanup'

  Describe "init_etcd_dcs_config_if_needed()"
    Context "when PATRONI_DCS_ETCD_SERVICE_ENDPOINT is set"
      setup() {
        PATRONI_DCS_ETCD_SERVICE_ENDPOINT="http://etcd-cluster:2379"
      }
      Before 'setup'

      un_setup() {
        unset PATRONI_DCS_ETCD_SERVICE_ENDPOINT
        unset ETCDCTL_API
        unset DCS_ENABLE_KUBERNETES_API
        unset ETCD3_HOSTS
        unset ETCD_HOSTS
      }
      After 'un_setup'

      It "sets the etcd configuration"
        When call init_etcd_dcs_config_if_needed
        The variable ETCDCTL_API should equal "2"
        The variable DCS_ENABLE_KUBERNETES_API should equal ""
        The variable ETCD_HOSTS should equal "http://etcd-cluster:2379"
        The variable ETCD3_HOSTS should be undefined
        The output should include "PATRONI_DCS_ETCD_SERVICE_ENDPOINT is set. Use etcd as DCS backend and unset DCS_ENABLE_KUBERNETES_API"
      End
    End

    Context "when PATRONI_DCS_ETCD_VERSION is set to 3"
      setup() {
        PATRONI_DCS_ETCD_VERSION="3"
        PATRONI_DCS_ETCD_SERVICE_ENDPOINT="http://etcd-cluster:2380"
      }
      Before 'setup'

      un_setup() {
        unset PATRONI_DCS_ETCD_VERSION
        unset PATRONI_DCS_ETCD_SERVICE_ENDPOINT
        unset ETCDCTL_API
        unset DCS_ENABLE_KUBERNETES_API
        unset ETCD3_HOSTS
        unset ETCD_HOSTS
      }
      After 'un_setup'

      It "sets the etcd configuration for version 3"
        When call init_etcd_dcs_config_if_needed
        The variable ETCDCTL_API should equal "3"
        The variable DCS_ENABLE_KUBERNETES_API should equal ""
        The variable ETCD3_HOSTS should equal "http://etcd-cluster:2380"
        The variable ETCD_HOSTS should be undefined
        The output should include "PATRONI_DCS_ETCD_SERVICE_ENDPOINT is set. Use etcd as DCS backend and unset DCS_ENABLE_KUBERNETES_API"
      End
    End
  End

  Describe "regenerate_spilo_configuration_and_start_postgres()"
    setup() {
      tmp_patroni_yaml="./tmp_patroni.yaml"
      touch $tmp_patroni_yaml
    }
    Before 'setup'

    un_setup() {
      unset RESTORE_DATA_DIR
      unset SPILO_CONFIGURATION
      rm -f $tmp_patroni_yaml
    }
    After 'un_setup'

    It "regenerates the Spilo configuration and starts PostgreSQL"
      # mock python3 /kb-scripts/generate_patroni_yaml.py tmp_patroni.yaml
      python3() {
        echo "bootstrap:
                initdb:
                - auth-host: md5
                - auth-local: trust" > "$tmp_patroni_yaml"
      }
      exec() {
        :
      }
      When call regenerate_spilo_configuration_and_start_postgres
      # with the ">> file 2>&1" redirect order, failed redirections report on stderr only
      The stderr should include "/home/postgres/.kb_set_up.log: No such file or directory"
      The status should be success
      The file "tmp_patroni.yaml" should be exist
      The contents of file "tmp_patroni.yaml" should include "bootstrap:"
      The contents of file "tmp_patroni.yaml" should include "auth-host: md5"
      The variable SPILO_CONFIGURATION should not be undefined
      The variable SPILO_CONFIGURATION should include "bootstrap:"
      The variable SPILO_CONFIGURATION should include "auth-host: md5"
    End
  End

  Describe "pending restart candidate selection"
    setup() {
      CURRENT_POD_NAME="pg-cluster-postgresql-0"
      EXPECTED_POD_NAMES="pg-cluster-postgresql-0,pg-cluster-postgresql-1,pg-cluster-postgresql-2"
      CLUSTER_NAMESPACE="default"
      CLUSTER_NAME="pg-cluster"
      POSTGRES_COMPONENT_SHORT_NAME="postgresql"
      KUBE_API_TMPDIR=$(mktemp -d -t pg-kube-api-XXXXXX)
      KUBERNETES_SERVICE_ACCOUNT_TOKEN_FILE="${KUBE_API_TMPDIR}/token"
      KUBERNETES_SERVICE_ACCOUNT_CA_FILE="${KUBE_API_TMPDIR}/ca.crt"
      printf '%s' "test-token" > "${KUBERNETES_SERVICE_ACCOUNT_TOKEN_FILE}"
      printf '%s' "test-ca" > "${KUBERNETES_SERVICE_ACCOUNT_CA_FILE}"
      export CLUSTER_NAMESPACE CLUSTER_NAME POSTGRES_COMPONENT_SHORT_NAME
      export KUBERNETES_SERVICE_ACCOUNT_TOKEN_FILE KUBERNETES_SERVICE_ACCOUNT_CA_FILE
      unset KUBE_API_FAIL KUBERNETES_API_HOST KUBERNETES_SERVICE_HOST EXPECTED_HOST
    }
    Before 'setup'

    un_setup() {
      unset CURRENT_POD_NAME
      unset EXPECTED_POD_NAMES
      unset CLUSTER_NAMESPACE
      unset CLUSTER_NAME
      unset POSTGRES_COMPONENT_SHORT_NAME
      unset KUBERNETES_SERVICE_ACCOUNT_TOKEN_FILE
      unset KUBERNETES_SERVICE_ACCOUNT_CA_FILE
      unset KUBE_API_FAIL KUBERNETES_API_HOST KUBERNETES_SERVICE_HOST EXPECTED_HOST
      rm -rf "${KUBE_API_TMPDIR}"
    }
    After 'un_setup'

    Mock curl
      if [[ "${KUBE_API_FAIL:-0}" == "1" ]]; then
        exit 22
      fi

      args=" $* "
      [[ "${args}" == *" --fail "* ]] || exit 64
      [[ "${args}" == *" --cacert ${KUBERNETES_SERVICE_ACCOUNT_CA_FILE} "* ]] || exit 65
      [[ "${args}" != *"test-token"* ]] || exit 66
      [[ "${args}" == *" --header @- "* ]] || exit 69
      [[ "$(cat)" == "Authorization: Bearer test-token" ]] || exit 70
      [[ "${args}" == *" --data-urlencode labelSelector=app.kubernetes.io/instance=pg-cluster,apps.kubeblocks.io/component-name=postgresql "* ]] || exit 67
      [[ "${args}" == *" https://${EXPECTED_HOST:-kubernetes.default.svc}:443/api/v1/namespaces/default/pods "* ]] || exit 68
      printf '%s' '{"items":[{"metadata":{"name":"pg-cluster-postgresql-2"}},{"metadata":{"name":"pg-cluster-postgresql-0"}},{"metadata":{"name":"pg-cluster-postgresql-1","deletionTimestamp":"2026-07-28T00:00:00Z"}}]}'
    End

    Context "Kubernetes API hosts"
      Parameters
        "fd00::1" "[fd00::1]"
        "[fd00::1]" "[fd00::1]"
        "10.0.0.1" "10.0.0.1"
        "api.example.com" "api.example.com"
      End

      It "formats API host $1 and passes authorization only on stdin"
        export KUBERNETES_SERVICE_HOST="$1" EXPECTED_HOST="$2"
        When call current_component_pod_names
        The output should equal "pg-cluster-postgresql-0,pg-cluster-postgresql-2"
        The status should be success
      End
    End

    It "prioritizes a pending standby leader over a lower-named replica"
      cluster_state='{"members":[{"name":"a","role":"replica","state":"streaming","pending_restart":true},{"name":"b","role":"standby_leader","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "a,b"
      The output should equal "b"
    End

    It "allows a pending replica when the standby leader is in archive recovery"
      cluster_state='{"members":[{"name":"a","role":"replica","state":"streaming","pending_restart":true},{"name":"b","role":"standby_leader","state":"in archive recovery"}]}'
      When call pending_restart_candidate "$cluster_state" "a,b"
      The output should equal "a"
    End

    It "blocks even a pending leader when a replica is in archive recovery"
      cluster_state='{"members":[{"name":"a","role":"leader","state":"running","pending_restart":true},{"name":"b","role":"replica","state":"in archive recovery"}]}'
      When call pending_restart_candidate "$cluster_state" "a,b"
      The output should equal ""
      The status should be success
    End

    It "selects a pending leader before replicas"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true},{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":true},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal "pg-cluster-postgresql-0"
      The status should be success
    End

    It "selects one pending replica by stable member name order"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true},{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal "pg-cluster-postgresql-1"
      The status should be success
    End

    It "selects no candidate while a member is restarting"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"restarting","pending_restart":true},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "selects no candidate while a member is stopped"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"stopped","pending_restart":true},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "selects no candidate while a member is starting"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"starting","pending_restart":true},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "selects no candidate when an expected member is absent"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "selects no candidate when the observed membership has an extra member"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":false},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":true},{"name":"pg-cluster-postgresql-3","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "selects no candidate when the expected membership contains duplicates"
      EXPECTED_POD_NAMES="pg-cluster-postgresql-0,pg-cluster-postgresql-1,pg-cluster-postgresql-1"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "$EXPECTED_POD_NAMES"
      The output should equal ""
      The status should be success
    End

    It "uses a fresh scale-out membership instead of the pod creation snapshot"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":false},{"name":"pg-cluster-postgresql-2","role":"replica","state":"streaming","pending_restart":false},{"name":"pg-cluster-postgresql-3","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "pg-cluster-postgresql-0,pg-cluster-postgresql-1,pg-cluster-postgresql-2,pg-cluster-postgresql-3"
      The output should equal "pg-cluster-postgresql-3"
      The status should be success
    End

    It "uses a fresh scale-in membership instead of the pod creation snapshot"
      cluster_state='{"members":[{"name":"pg-cluster-postgresql-0","role":"leader","state":"running","pending_restart":false},{"name":"pg-cluster-postgresql-1","role":"replica","state":"streaming","pending_restart":true}]}'
      When call pending_restart_candidate "$cluster_state" "pg-cluster-postgresql-0,pg-cluster-postgresql-1"
      The output should equal "pg-cluster-postgresql-1"
      The status should be success
    End

    It "extracts only live component pods from the Kubernetes API response"
      pod_list='{"items":[{"metadata":{"name":"pg-cluster-postgresql-2"}},{"metadata":{"name":"pg-cluster-postgresql-0"}},{"metadata":{"name":"pg-cluster-postgresql-1","deletionTimestamp":"2026-07-28T00:00:00Z"}}]}'
      When call component_pod_names_from_api "$pod_list"
      The output should equal "pg-cluster-postgresql-0,pg-cluster-postgresql-2"
      The status should be success
    End

    It "reads component membership with the bearer token only on stdin"
      When call current_component_pod_names
      The output should equal "pg-cluster-postgresql-0,pg-cluster-postgresql-2"
      The status should be success
    End

    It "fails closed when the Kubernetes API membership read fails"
      export KUBE_API_FAIL=1
      When call current_component_pod_names
      The output should equal ""
      The status should be failure
    End
  End

  Describe "Patroni watchdog requests"
    # Record calls on fd 3 even when the watchdog captures stdout.
    exercise_watchdog() (
      local scenario=$1 round=1 CURRENT_POD_NAME=b
      if [[ "$scenario" == empty-name ]]; then CURRENT_POD_NAME=""; fi
      sleep() { echo "sleep$1" >&3; round=2; }
      current_component_pod_names() { echo pods >&3; echo a,b; }
      wait_pod_restarted() { echo wait >&3; }
      curl() {
        local request=${!#} other=false state=streaming
        if [[ "$*" == "-m 30 -XPOST http://localhost:8008/restart" ]]; then
          echo post >&3
          return
        fi
        [[ "$*" == "--connect-timeout 3 --max-time 5 -s $request" ]] || echo invalid >&3
        if [[ "$request" == http://localhost:8008 ]]; then
          echo self >&3
          case "$scenario:$round" in
            cleared:2|not-pending:1) echo '{"state":"running","pending_restart":false}' ;;
            empty-self:2) return 0 ;;
            stopped:2) echo '{"state":"stopped","pending_restart":true}' ;;
            unknown:*|degraded:2) echo '{"state":"running","replication_state":"unknown","pending_restart":true}' ;;
            standby:*) echo '{"role":"standby_leader","state":"in archive recovery","pending_restart":true}' ;;
            replica:*|leader:*) printf '{"role":"%s","state":"in archive recovery","pending_restart":true}' "$scenario" ;;
            archive-replica:*|archive-standby_leader:*)
              printf '{"role":"%s","state":"running","replication_state":"in archive recovery","pending_restart":true}' "${scenario#archive-}" ;;
            legacy:*) echo '{"state":"streaming","pending_restart":true}' ;;
            empty-replication:*) echo '{"state":"running","replication_state":"","pending_restart":true}' ;;
            *) echo '{"state":"running","replication_state":"streaming","pending_restart":true}' ;;
          esac
          [[ "$scenario" != "timeout-self-$round" ]]
        elif [[ "$request" == http://localhost:8008/cluster ]]; then
          echo cluster >&3
          # A nonwinner must not use a later snapshot that would elect it.
          case "$scenario:$round" in
            other-first:1|other-second:2) other=true ;;
            unhealthy:2|no-candidate:1|empty-name:1) state=stopped ;;
          esac
          printf '{"members":[{"name":"a","role":"replica","state":"%s","pending_restart":%s},{"name":"b","role":"replica","state":"streaming","pending_restart":true}]}' "$state" "$other"
          [[ "$scenario" != "timeout-cluster-$round" ]]
        else
          echo invalid >&3
          return 1
        fi
      }
      restart_pending_once 3>&1 >/dev/null | paste -sd ' ' -
    )

    Parameters
      other-first       "self cluster pods"
      no-candidate      "self cluster pods"
      empty-name        "self cluster pods"
      other-second      "self cluster pods sleep5 cluster pods"
      unhealthy         "self cluster pods sleep5 cluster pods"
      not-pending       "self"
      unknown           "self"
      leader            "self"
      replica           "self"
      cleared           "self cluster pods sleep5 cluster pods self"
      empty-self        "self cluster pods sleep5 cluster pods self"
      stopped           "self cluster pods sleep5 cluster pods self"
      degraded          "self cluster pods sleep5 cluster pods self"
      timeout-self-1    "self"
      timeout-cluster-1 "self cluster"
      timeout-cluster-2 "self cluster pods sleep5 cluster"
      timeout-self-2    "self cluster pods sleep5 cluster pods self"
      streaming         "self cluster pods sleep5 cluster pods self post wait"
      standby           "self cluster pods sleep5 cluster pods self post wait"
      archive-replica        "self"
      archive-standby_leader "self cluster pods sleep5 cluster pods self post wait"
      legacy            "self cluster pods sleep5 cluster pods self post wait"
      empty-replication "self cluster pods sleep5 cluster pods self post wait"
    End

    It "checks the request order and restart decision for $1"
      When call exercise_watchdog "$1"
      The output should equal "$2"
      The status should be success
    End
  End

  Describe "wait_pod_restarted()"
    exercise_wait() (
      local scenario=$1 retries=0 CURRENT_POD_NAME=pg
      sleep() { [[ "$1" == 3 ]] || exit 1; retries=$((retries + 1)); }
      curl() {
        [[ "$*" == "--connect-timeout 3 --max-time 5 -s http://localhost:8008/cluster" ]] || return 1
        if [[ "$retries" == 0 || "$scenario" == persistent ]]; then
          case "$scenario" in
            timeout) echo '{"members":[{"name":"pg","pending_restart":false}]}'; return 28 ;;
            empty) return 0 ;;
            missing) echo '{"members":[]}'; return ;;
            malformed) echo '{'; return ;;
            pending|persistent) echo '{"members":[{"name":"pg","pending_restart":true}]}'; return ;;
            omitted) echo '{"members":[{"name":"pg"}]}'; return ;;
          esac
        fi
        echo '{"members":[{"name":"pg","pending_restart":false}]}'
      }
      wait_pod_restarted 2>/dev/null
      echo "$retries"
    )

    Parameters
      timeout 1
      empty 1
      missing 1
      malformed 1
      pending 1
      persistent 10
      omitted 0
      cleared 0
    End

    It "retries $2 times for $1"
      When call exercise_wait "$1"
      The output should equal "$2"
      The status should be success
    End
  End
End
