#!/bin/bash

validate_required_envs() {
  local name
  for name in CURRENT_POD_NAME CURRENT_SHARD_COMPONENT_NAME CLUSTER_NAMESPACE CLUSTER_DOMAIN; do
    if [[ -z ${!name:-} ]]; then
      echo "Error: Required environment variable $name is not set." >&2
      return 1
    fi
  done
}

resolve_service_port() {
  local port=${SERVICE_PORT:-6379}
  if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
    echo "Error: SERVICE_PORT must be an integer between 1 and 65535." >&2
    return 1
  fi
  echo "$port"
}

resolve_operation_timeout() {
  local seconds=${CLUSTER_DATA_OPERATION_TIMEOUT:-1800}
  if [[ ! $seconds =~ ^[1-9][0-9]*$ ]]; then
    echo "Error: CLUSTER_DATA_OPERATION_TIMEOUT must be a positive integer." >&2
    return 1
  fi
  echo "$seconds"
}

build_node_endpoint() {
  echo "$CURRENT_POD_NAME.$CURRENT_SHARD_COMPONENT_NAME-headless.$CLUSTER_NAMESPACE.svc.$CLUSTER_DOMAIN:$1"
}

do_rebalance() {
  local ep=$1 t=$2 rc=0 tls=disabled auth=disabled
  local -a tls_args
  if ! command -v timeout >/dev/null 2>&1; then
    echo "Error: The timeout command is required for rebalance." >&2
    return 1
  fi

  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  (( ${#tls_args[@]} > 0 )) && tls=enabled
  [[ -n ${REDIS_DEFAULT_PASSWORD:-} ]] && auth=enabled
  echo "endpoint=$ep port=${ep##*:} timeout=${t}s tls=$tls auth=$auth"

  if [[ $auth == enabled ]]; then
    REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD" timeout "$t" redis-cli "${tls_args[@]}" \
      --cluster rebalance "$ep" --cluster-use-empty-masters --cluster-yes || rc=$?
  else
    unset REDISCLI_AUTH
    timeout "$t" redis-cli "${tls_args[@]}" \
      --cluster rebalance "$ep" --cluster-use-empty-masters --cluster-yes || rc=$?
  fi

  if (( rc == 124 )); then
    echo "Error: Rebalance reached the timeout of ${t}s." >&2
  fi
  return "$rc"
}

# Allow ShellSpec to load the functions without running the operation.
${__SOURCED__:+false} : || return 0

validate_required_envs || exit 1
port=$(resolve_service_port) || exit 1
operation_timeout=$(resolve_operation_timeout) || exit 1
endpoint=$(build_node_endpoint "$port") || exit 1
do_rebalance "$endpoint" "$operation_timeout"
exit $?
