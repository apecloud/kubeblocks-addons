#!/bin/bash

tmp_patroni_yaml="tmp_patroni.yaml"

function patroni_get() {
  curl --connect-timeout 3 --max-time 5 -s "http://localhost:8008${1:-}"
}

function wait_pod_restarted() {
  local i result pending_restart
  for i in $(seq 1 10); do
    if result=$(patroni_get /cluster) &&
       pending_restart=$(jq -r --arg pod "$CURRENT_POD_NAME" '.members[] | select(.name == $pod) | .pending_restart' <<< "$result") &&
       [[ -n "$pending_restart" && "$pending_restart" != "true" ]]; then
      break
    fi
    sleep 3
  done
}

# NOTE: this loop used to compare a 6-parameter whitelist against the primary
# and skip the restart when those values matched — which starved every OTHER
# restart-class parameter (shared_buffers, max_wal_senders, archive_mode, ...):
# secondaries kept the old value and stayed pending_restart forever. Patroni's
# own per-member pending_restart flag (already checked at the top of the loop)
# is the ground truth for "this node needs a restart"; no extra gate is needed.

# Select one cluster-wide restart candidate from a Patroni cluster snapshot.
# The leader goes first when it is pending; otherwise replicas are ordered by
# member name. Every pod therefore reaches the same decision before posting to
# its local /restart endpoint.
function pending_restart_candidate() {
  local cluster_state=$1
  local expected_pod_names=$2

  printf '%s\n' "${cluster_state}" | jq -r --arg expected "${expected_pod_names}" '
    def is_leader: .role == "leader" or .role == "standby_leader";
    def healthy: .state == "running" or .state == "streaming" or
      (.role == "standby_leader" and .state == "in archive recovery");
    ($expected | split(",")) as $expected_names |
    (.members // []) as $members |
    ([$members[]?.name]) as $observed_names |
    if $expected == ""
       or ($expected_names | any(. == ""))
       or (($expected_names | unique | length) != ($expected_names | length))
       or (($observed_names | unique | length) != ($observed_names | length))
       or (($expected_names | sort) != ($observed_names | sort))
       or any($members[]?; (healthy | not))
    then
      ""
    else
      (([$members[]? | select(is_leader and .pending_restart == true) | .name] | sort | .[0]) //
       ([$members[]? | select((is_leader | not) and .pending_restart == true) | .name] | sort | .[0]) //
       "")
    end
  '
}

function component_pod_names_from_api() {
  local pod_list=$1

  printf '%s\n' "${pod_list}" | jq -er '
    [.items[]?
      | select(.metadata.deletionTimestamp == null)
      | .metadata.name
      | select(type == "string" and length > 0)] as $names |
    if ($names | length) == 0 then
      error("component pod list is empty")
    else
      $names | sort | join(",")
    end
  '
}

# Component vars are expanded into a Pod only at creation, so podNames becomes
# stale after scale-out or scale-in. Query the live component Pods for every
# arbitration snapshot; a failed or empty API read leaves the loop fail-closed.
function current_component_pod_names() {
  local token_file="${KUBERNETES_SERVICE_ACCOUNT_TOKEN_FILE:-/var/run/secrets/kubernetes.io/serviceaccount/token}"
  local ca_file="${KUBERNETES_SERVICE_ACCOUNT_CA_FILE:-/var/run/secrets/kubernetes.io/serviceaccount/ca.crt}"
  local api_host="${KUBERNETES_API_HOST:-${KUBERNETES_SERVICE_HOST:-kubernetes.default.svc}}"
  local api_port="${KUBERNETES_API_PORT:-${KUBERNETES_SERVICE_PORT_HTTPS:-443}}"
  local selector token pod_list

  [[ -n "${CLUSTER_NAMESPACE:-}" && -n "${CLUSTER_NAME:-}" && -n "${POSTGRES_COMPONENT_SHORT_NAME:-}" ]] || return 1
  [[ -r "${token_file}" && -r "${ca_file}" ]] || return 1

  selector="app.kubernetes.io/instance=${CLUSTER_NAME},apps.kubeblocks.io/component-name=${POSTGRES_COMPONENT_SHORT_NAME}"
  token=$(<"${token_file}") || return 1
  [[ -n "${token}" ]] || return 1

  if [[ "$api_host" == *:* && "$api_host" != "["*"]" ]]; then
    api_host="[$api_host]"
  fi

  pod_list=$(printf 'Authorization: Bearer %s\n' "${token}" | curl \
    --fail \
    --silent \
    --show-error \
    --connect-timeout 3 \
    --max-time 5 \
    --cacert "${ca_file}" \
    --header @- \
    --get \
    --data-urlencode "labelSelector=${selector}" \
    "https://${api_host}:${api_port}/api/v1/namespaces/${CLUSTER_NAMESPACE}/pods") || return 1

  component_pod_names_from_api "${pod_list}"
}

function current_restart_candidate() {
  local result expected_pod_names
  result=$(patroni_get /cluster) || return 1
  expected_pod_names=$(current_component_pod_names) || return 1
  pending_restart_candidate "$result" "$expected_pod_names"
}

function local_pod_ready_for_pending_restart() {
  local pod_info
  pod_info=$(patroni_get) || return 1
  [[ -n "$pod_info" ]] || return 1
  jq -e '.pending_restart == true and
    (.state == "running" or .state == "streaming" or
     (.role == "standby_leader" and .state == "in archive recovery")) and
    (.replication_state == null or .replication_state == "" or
     .replication_state == "streaming" or
     (.role == "standby_leader" and .replication_state == "in archive recovery"))' <<< "$pod_info" >/dev/null
}

function restart_pending_once() {
  local restart_candidate
  local_pod_ready_for_pending_restart || return 0
  restart_candidate=$(current_restart_candidate) || return 0
  [[ -n "$restart_candidate" && "$restart_candidate" == "${CURRENT_POD_NAME:-}" ]] || return 0

  # Only the winner starts the delay. A new winner must wait its own five seconds.
  sleep 5
  restart_candidate=$(current_restart_candidate) || return 0
  [[ -n "$restart_candidate" && "$restart_candidate" == "${CURRENT_POD_NAME:-}" ]] || return 0
  local_pod_ready_for_pending_restart || return 0

  echo "$(date) ${CURRENT_POD_NAME} is pending restart, restart it"
  curl -m 30 -XPOST http://localhost:8008/restart
  wait_pod_restarted
}

function restart_for_pending_restart_flag() {
  while true; do
    sleep 5
    restart_pending_once
  done
}

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/kb-scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

init_etcd_dcs_config_if_needed() {
  if ! is_empty "$PATRONI_DCS_ETCD_SERVICE_ENDPOINT"; then
    echo "PATRONI_DCS_ETCD_SERVICE_ENDPOINT is set. Use etcd as DCS backend and unset DCS_ENABLE_KUBERNETES_API"
    export ETCDCTL_API=${PATRONI_DCS_ETCD_VERSION:-'2'}
    export DCS_ENABLE_KUBERNETES_API=""
    # if ETCD exist, unset KUBERNETES_SERVICE_HOST to use ETCD as DCS
    unset KUBERNETES_SERVICE_HOST
    if [ "$ETCDCTL_API" = "3" ]; then
      export ETCD3_HOSTS=$PATRONI_DCS_ETCD_SERVICE_ENDPOINT
    else
      export ETCD_HOSTS=$PATRONI_DCS_ETCD_SERVICE_ENDPOINT
    fi
    SCOPE="${CLUSTER_NAME}-${POSTGRES_COMPONENT_NAME}-patroni${CLUSTER_UID: -8}"
  else
    SCOPE=${POSTGRES_COMPONENT_NAME}
  fi
  export SCOPE
}

regenerate_spilo_configuration_and_start_postgres() {
  restart_for_pending_restart_flag >> /home/postgres/.kb_set_up.log 2>&1 &
  echo "$(date) restart_for_pending_restart_flag PID=$!" >> /home/postgres/.kb_set_up.log
  if [ -f "${RESTORE_DATA_DIR}"/kb_restore.signal ]; then
      chown -R postgres "${RESTORE_DATA_DIR}"
  fi
  # Ensure postgres user owns the entire config directory (Patroni needs to write pg_hba.conf, etc.)
  chown -R postgres:postgres /home/postgres/pgdata/conf
  python3 /kb-scripts/generate_patroni_yaml.py $tmp_patroni_yaml
  # SPILO_CONFIGURATION is defined by spilo image
  SPILO_CONFIGURATION=$(cat $tmp_patroni_yaml)
  export SPILO_CONFIGURATION
  exec /launch.sh init
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
load_common_library
init_etcd_dcs_config_if_needed
regenerate_spilo_configuration_and_start_postgres
