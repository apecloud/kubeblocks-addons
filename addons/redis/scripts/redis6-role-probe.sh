#!/bin/bash

# Shared with redis-start.sh. Pass the credential's variable name so xtrace
# cannot expand its value at the call site.
redis6_probe_cli() (
  set +x
  local seconds=$1 credential=$2
  shift 2
  if [[ -n "${!credential}" ]]; then
    export REDISCLI_AUTH="${!credential}"
  fi
  timeout "$seconds" redis-cli $REDIS_CLI_TLS_CMD --raw "$@"
)

redis6_sentinel_master() {
  # Redis 6.0 Sentinel accepts the password-only form of AUTH.
  redis6_probe_cli "$1" SENTINEL_PASSWORD -h "$2" -p "${SENTINEL_SERVICE_PORT:-26379}" \
    SENTINEL get-master-addr-by-name "${CUSTOM_SENTINEL_MASTER_NAME:-$REDIS_COMPONENT_NAME}"
}

sentinel_vote() {
  local reply
  if reply=$(redis6_sentinel_master 1 "$1"); then
    if [[ "$reply" == "${CURRENT_POD_IP:?}"$'\n'"${SERVICE_PORT:-6379}" ]]; then
      echo self
    elif [[ -z "$reply" ]]; then
      echo unregistered
    fi
  fi
}

probe_redis_60_role() {
  local reply sentinel
  local votes=0 unregistered=0
  local -a sentinels
  reply=$(redis6_probe_cli 1 REDIS_DEFAULT_PASSWORD -p "${SERVICE_PORT:-6379}" ROLE) || return 1
  case "${reply%%$'\n'*}" in
    slave) printf secondary; return ;;
    master) ;;
    *) return 1 ;;
  esac

  IFS=, read -ra sentinels <<< "${SENTINEL_POD_FQDN_LIST:?}"
  # Poll concurrently to fit the three-second role probe timeout even if a Sentinel is down.
  while read -r reply; do
    case "$reply" in
      self) ((++votes)) ;;
      unregistered) ((++unregistered)) ;;
    esac
  done < <(
    for sentinel in "${sentinels[@]}"; do sentinel_vote "$sentinel" & done
    wait
  )
  # postProvision targets the initial primary before the first SENTINEL MONITOR.
  if (( votes > ${#sentinels[@]} / 2 )); then
    printf primary
  elif (( unregistered == ${#sentinels[@]} )) &&
       [[ "$CURRENT_POD_NAME" == "$(min_lexicographical_order_pod "${REDIS_POD_NAME_LIST:?}")" ]]; then
    printf primary
  else
    printf secondary
  fi
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
if [[ "$SERVICE_VERSION" != 6.0* || -z "$SENTINEL_COMPONENT_NAME" || "$FIXED_POD_IP_ENABLED" == true ||
      -f /data/.fixed_pod_ip_enabled || -n "$REDIS_ADVERTISED_PORT" || -n "$REDIS_LB_ADVERTISED_PORT" || -n "$REDIS_HOST_NETWORK_PORT" ]]; then
  exec /tools/dbctl redis getrole
fi
set +x
source /scripts/common.sh
probe_redis_60_role
