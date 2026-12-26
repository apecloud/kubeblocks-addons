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

  Describe "init_standby_credentials_if_needed()"
    setup() {
      STANDBY_HOST="remote.example"
      PGUSER_STANDBY="standby"
      PGPASSWORD_STANDBY="local-random"
      unset KB_PGUSER_STANDBY
      unset KB_PGPASSWORD_STANDBY
    }
    Before 'setup'

    un_setup() {
      unset STANDBY_HOST
      unset PGUSER_STANDBY
      unset PGPASSWORD_STANDBY
      unset KB_PGUSER_STANDBY
      unset KB_PGPASSWORD_STANDBY
    }
    After 'un_setup'

    It "fails closed when a remote host has no remote password"
      When call init_standby_credentials_if_needed
      The status should be failure
      The stderr should include "FATAL: standby host is set but remote replication password is missing"
      The variable PGPASSWORD_STANDBY should equal "local-random"
    End

    It "uses the remote serviceRef credentials when they are complete"
      KB_PGUSER_STANDBY="remote-repl"
      KB_PGPASSWORD_STANDBY="remote-secret"
      When call init_standby_credentials_if_needed
      The status should be success
      The output should include "standby cluster: using remote replication credentials from serviceRef"
      The variable PGUSER_STANDBY should equal "remote-repl"
      The variable PGPASSWORD_STANDBY should equal "remote-secret"
    End

    It "keeps local credentials when no remote host is configured"
      unset STANDBY_HOST
      When call init_standby_credentials_if_needed
      The status should be success
      The variable PGUSER_STANDBY should equal "standby"
      The variable PGPASSWORD_STANDBY should equal "local-random"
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

    It "propagates restore replica configuration when the restore signal exists"
      RESTORE_DATA_DIR="$(mktemp -d -t pg-restore-data-XXXXXX)"
      touch "${RESTORE_DATA_DIR}/kb_restore.signal"
      export RESTORE_DATA_DIR
      python3() {
        echo "postgresql:
                create_replica_methods:
                - restore_data
                - basebackup
                restore_data:
                  command: bash /home/postgres/pgdata/kb_restore/kb_restore.sh --replica" > "$tmp_patroni_yaml"
      }
      chown() {
        :
      }
      exec() {
        :
      }
      When call regenerate_spilo_configuration_and_start_postgres
      The stderr should include "/home/postgres/.kb_set_up.log: No such file or directory"
      The status should be success
      The variable SPILO_CONFIGURATION should include "create_replica_methods:"
      The variable SPILO_CONFIGURATION should include "restore_data"
      The variable SPILO_CONFIGURATION should include "kb_restore.sh --replica"
      rm -rf "${RESTORE_DATA_DIR}"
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
      unset KUBERNETES_API_PORT KUBERNETES_SERVICE_PORT_HTTPS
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
      unset KUBERNETES_API_PORT KUBERNETES_SERVICE_PORT_HTTPS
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
      [[ "${args}" != *test-token* && "${args}" == *" --header @- "* ]] || exit 66
      IFS= read -r header && [[ "$header" == "Authorization: Bearer test-token" ]] || exit 69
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

    It "reads the current component membership from the Kubernetes API"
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

  Describe "pending restart arbitration across two snapshots"
    streaming='{"role":"replica","state":"running","replication_state":"streaming","pending_restart":true}'
    archive='{"role":"standby_leader","state":"running","replication_state":"in archive recovery","pending_restart":true}'

    exercise_decision() (
      local initial=$1 final=$2 first=$3 second=$4 action=deferred
      CURRENT_POD_NAME=$5
      patroni_get() {
        if [[ "$action" == deferred ]]; then echo "$initial"; else echo "$final"; fi
      }
      current_restart_candidate() {
        if [[ "$action" == deferred ]]; then echo "$first"; else echo "$second"; fi
      }
      sleep() { action=waited; }
      curl() { action=posted; }
      wait_pod_restarted() { :; }
      restart_pending_once >/dev/null
      echo "$action"
    )

    It "restarts a streaming replica with separate runtime and replication states"
      When call exercise_decision "$streaming" "$streaming" pg pg pg
      The output should equal posted
    End

    It "accepts archive recovery for a standby leader in both local checks"
      When call exercise_decision "$archive" "$archive" pg pg pg
      The output should equal posted
    End

    It "accepts a running leader with an absent or empty replication state"
      initial='{"role":"primary","state":"running","pending_restart":true}'
      final='{"role":"primary","state":"running","replication_state":"","pending_restart":true}'
      When call exercise_decision "$initial" "$final" pg pg pg
      The output should equal posted
    End

    Context "local readiness"
      Parameters
        "empty local response" ""
        "replica in archive recovery" '{"role":"replica","state":"running","replication_state":"in archive recovery","pending_restart":true}'
        "single-field replica in archive recovery" '{"role":"replica","state":"in archive recovery","pending_restart":true}'
        "unknown runtime state" '{"role":"replica","state":"unknown","replication_state":"streaming","pending_restart":true}'
        "unknown replication state" '{"role":"replica","state":"running","replication_state":"unknown","pending_restart":true}'
        "invalid replication state" '{"role":"replica","state":"running","replication_state":false,"pending_restart":true}'
        "cleared pending flag" '{"role":"replica","state":"running","replication_state":"streaming","pending_restart":false}'
      End

      It "defers before the delay for $1"
        When call exercise_decision "$2" "$streaming" pg pg pg
        The output should equal deferred
      End

      It "cancels the restart after the delay for $1"
        When call exercise_decision "$streaming" "$2" pg pg pg
        The output should equal waited
      End
    End

    It "does not enter the delay when another pod wins the first snapshot"
      When call exercise_decision "$streaming" "$streaming" other pg pg
      The output should equal deferred
    End

    It "does not post if another pod takes priority during the delay"
      When call exercise_decision "$streaming" "$streaming" pg other pg
      The output should equal waited
    End

    It "does not post if the second snapshot has no candidate"
      When call exercise_decision "$streaming" "$streaming" pg "" pg
      The output should equal waited
    End

    It "never matches an empty candidate to an empty pod name"
      When call exercise_decision "$streaming" "$streaming" "" "" ""
      The output should equal deferred
    End
  End

  Describe "wait_pod_restarted()"
    poll_until_cleared() (
      CURRENT_POD_NAME=pg
      local attempt=1
      sleep() { attempt=$((attempt + 1)); }
      patroni_get() {
        case "$attempt" in
          1) return 0 ;;
          2) echo '{"members":[]}' ;;
          *) echo '{"members":[{"name":"pg","pending_restart":false}]}' ;;
        esac
      }
      wait_pod_restarted
      echo "$attempt"
    )

    It "retries empty responses and missing members until pending is cleared"
      When call poll_until_cleared
      The output should equal 3
    End
  End

  Describe "Patroni watchdog requests"
    # Simulate one decision and record requests across command substitutions.
    exercise_watchdog() (
      CURRENT_POD_NAME=pg
      local role=$1 fault=$2 calls
      calls=$(mktemp)
      trap 'rm -f "$calls"' EXIT
      sleep() { :; }
      current_component_pod_names() { echo pg; }
      curl() {
        local request=${!#}
        if [[ "$request" == http://localhost:8008/restart ]]; then
          [[ "$*" == "-m 30 -XPOST $request" ]] || echo invalid >> "$calls"
          echo post >> "$calls"
          return
        fi
        [[ " $* " == *" --connect-timeout 3 "* && " $* " == *" --max-time 5 "* ]] || echo invalid >> "$calls"
        if [[ "$request" == http://localhost:8008 ]]; then
          echo self >> "$calls"
          printf '{"role":"%s","state":"in archive recovery","pending_restart":true}' "$role"
        elif [[ "$request" == http://localhost:8008/cluster ]]; then
          echo cluster >> "$calls"
          if grep -q post "$calls"; then
            echo '{"members":[{"name":"pg","pending_restart":false}]}'
          elif [[ "$fault" == unhealthy && $(wc -l < "$calls") -eq 3 ]]; then
            echo '{"members":[{"name":"pg","role":"replica","state":"in archive recovery","pending_restart":true}]}'
          else
            echo '{"members":[{"name":"pg","role":"standby_leader","state":"in archive recovery","pending_restart":true}]}'
          fi
        else
          echo invalid >> "$calls"
          return 1
        fi
        # Even a complete-looking response must be discarded on timeout.
        if [[ "$fault" != unhealthy && $(wc -l < "$calls") -eq $fault ]]; then return 28; fi
      }
      restart_pending_once >/dev/null
      paste -sd ' ' "$calls"
    )

    Parameters
      standby_leader 0 "self cluster cluster self post cluster"
      replica 0 "self"
      leader 0 "self"
      standby_leader unhealthy "self cluster cluster self"
      standby_leader 1 "self"
      standby_leader 2 "self cluster"
      standby_leader 3 "self cluster cluster"
      standby_leader 4 "self cluster cluster self"
      standby_leader 6 "self cluster cluster self post cluster cluster"
    End

    It "bounds requests for $1 with fault $2 (0 means success, numbers indicate timed-out requests)"
      When call exercise_watchdog "$1" "$2"
      The output should equal "$3"
      The status should be success
    End
  End
End
