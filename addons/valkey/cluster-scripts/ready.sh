#!/bin/bash
# A failure on a remote shard must not take every local endpoint offline.
check_ready() {
  local reply cli=()
  build_probe_cli
  if ! reply=$("${cli[@]}" PING 2>/dev/null) || [[ "$reply" != PONG ]]; then
    echo "action=readiness phase=ping retry_safe=yes detail=local PING failed" >&2
    return 1
  fi
  probe_cluster_role >/dev/null
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # shellcheck source=/dev/null
  source /scripts/check-role.sh
  check_ready
fi
