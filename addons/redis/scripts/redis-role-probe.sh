#!/bin/bash

# Used by the xtrace helpers in common.sh.
# shellcheck disable=SC2034
ut_mode=false
dbctl_bin=/tools/dbctl

load_common_library() {
  # shellcheck disable=SC1091
  source /scripts/common.sh
}

uses_numeric_sentinel_probe() {
  ! is_empty "$SENTINEL_COMPONENT_NAME" &&
    [[ $SERVICE_VERSION == [1-5].* || $SERVICE_VERSION == 6.[01].* ]] &&
    is_empty "$FIXED_POD_IP_ENABLED" &&
    is_empty "$LOAD_BALANCER_ENABLED" &&
    is_empty "$REDIS_ADVERTISED_PORT" &&
    is_empty "$REDIS_LB_ADVERTISED_PORT" &&
    is_empty "$REDIS_LB_ADVERTISED_HOST" &&
    is_empty "$REDIS_HOST_NETWORK_PORT"
}

get_role_from_sentinel() {
  local reply host port status=1 flags=$-
  local -a tls auth=()
  unset_xtrace_when_ut_mode_false
  read -ra tls <<< "$REDIS_CLI_TLS_CMD"
  if ! is_empty "$SENTINEL_PASSWORD"; then
    auth=(-a "$SENTINEL_PASSWORD")
  fi
  if reply=$(timeout 2 redis-cli "${tls[@]}" -h "${SENTINEL_HEADLESS_SERVICE_NAME:-${KB_CLUSTER_COMP_NAME}-sentinel-headless}" \
      -p "${SENTINEL_SERVICE_PORT:-26379}" "${auth[@]}" SENTINEL get-master-addr-by-name \
      "${CUSTOM_SENTINEL_MASTER_NAME:-$KB_CLUSTER_COMP_NAME}" 2>/dev/null) &&
     { read -r host; read -r port; } <<< "$reply" &&
     [[ -n $host && $port =~ ^[0-9]+$ ]]; then
    # Only a FQDN may be a prefix. A Pod IP must match exactly.
    if [[ ($host == "$CURRENT_POD_IP" || ( -n $KB_POD_FQDN && $host == "$KB_POD_FQDN"* )) && $port == "$SERVICE_PORT" ]]; then
      printf '%s' primary
    else
      printf '%s' secondary
    fi
    status=0
  fi
  # Restore tracing only if the caller enabled it.
  [[ $flags == *x* ]] && set_xtrace_when_ut_mode_false
  return "$status"
}

get_role_from_local() {
  local info status=1 flags=$-
  local -a tls auth=()
  unset_xtrace_when_ut_mode_false
  read -ra tls <<< "$REDIS_CLI_TLS_CMD"
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    auth=(-a "$REDIS_DEFAULT_PASSWORD")
  fi
  # redis-cli can exit successfully with a server error instead of INFO.
  if info=$(timeout 1 redis-cli "${tls[@]}" -h 127.0.0.1 -p "${SERVICE_PORT:-6379}" \
      "${auth[@]}" INFO replication 2>/dev/null); then
    if [[ $info =~ (^|$'\n')role:master($'\r'|$'\n'|$) ]]; then
      printf '%s' primary
      status=0
    elif [[ $info =~ (^|$'\n')role:slave($'\r'|$'\n'|$) ]]; then
      printf '%s' secondary
      status=0
    fi
  fi
  [[ $flags == *x* ]] && set_xtrace_when_ut_mode_false
  return "$status"
}

main() {
  load_common_library || exit 1
  if ! uses_numeric_sentinel_probe; then
    exec "$dbctl_bin" redis getrole
  fi
  get_role_from_sentinel || get_role_from_local || exit 1
}

# ShellSpec includes the functions without running the probe.
${__SOURCED__:+false} : || return 0
main
