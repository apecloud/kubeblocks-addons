#!/bin/bash
# valkey-member-leave.sh — memberLeave lifecycle action.
#
# Called by KubeBlocks when a pod is being removed from the component
# (scale-in, pod eviction).  KubeBlocks injects:
#   KB_LEAVE_MEMBER_POD_NAME  — name of the pod being removed
#   KB_LEAVE_MEMBER_POD_FQDN — FQDN of the pod being removed
#
# When Sentinel is present:
#   - If the leaving pod is a secondary: no Sentinel action is needed.
#     Sentinel auto-detects the pod going down and excludes it from quorum
#     and election decisions via down-after-milliseconds + replica-timeout.
#   - For a primary or an unknown role, check Sentinel's view and verify
#     the new primary by run ID before allowing the member to leave.
#
# Without Sentinel a known primary cannot leave. If the leaving process is
# already down on replay, require exactly one surviving primary.
#
# Note: SENTINEL RESET is intentionally NOT called from this script. See the
# detailed comment above member_leave_main for rationale.

# shellcheck disable=SC2034
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

set -e

port="${SERVICE_PORT:-6379}"

load_common_library() {
  # shellcheck source=/dev/null
  source /scripts/common.sh
}
sentinel_port="${SENTINEL_SERVICE_PORT:-26379}"

build_data_cli() {
  local host="${1}"
  _data_cli_cmd=(valkey-cli --no-auth-warning -h "${host}" -p "${port}")
  if [ -n "${VALKEY_DEFAULT_PASSWORD}" ]; then
    _data_cli_cmd+=(-a "${VALKEY_DEFAULT_PASSWORD}")
  fi
  if [ -n "${VALKEY_CLI_TLS_ARGS}" ]; then
    # shellcheck disable=SC2206
    _data_cli_cmd+=(${VALKEY_CLI_TLS_ARGS})
  fi
}

# redis_version is a compatibility marker. Only a released valkey_version
# with the coordinated failover fix (valkey-io/valkey#4068) opts in.
parse_sentinel_failover_mode() {
  awk '
    /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM|LOADING|BUSY|MASTERDOWN)( |$))/ { bad = 1 }
    /^(# Server$|redis_version:|valkey_version:)/ { server = 1 }
    /^valkey_version:/ { version = substr($0, length("valkey_version:") + 1); matches++ }
    END {
      if (bad || !server || matches > 1) exit 1
      if (version ~ /^[0-9]+\.[0-9]+\.[0-9]+$/) {
        split(version, parts, "[.]")
        maj = parts[1] + 0
        min = parts[2] + 0
        pat = parts[3] + 0
        if (maj > 9 || (maj == 9 && (min >= 2 || (min == 1 && pat >= 1) || (min == 0 && pat >= 5)))) {
          print "coordinated"
          exit
        }
      }
      print "legacy"
    }
  ' <<< "${1//$'\r'/}"
}

build_sentinel_cli() {
  local host="${1}"
  _sentinel_cli_cmd=(valkey-cli --no-auth-warning -h "${host}" -p "${sentinel_port}")
  if [ -n "${SENTINEL_PASSWORD}" ]; then
    _sentinel_cli_cmd+=(-a "${SENTINEL_PASSWORD}")
  fi
  if [ -n "${VALKEY_CLI_TLS_ARGS}" ]; then
    # shellcheck disable=SC2206
    _sentinel_cli_cmd+=(${VALKEY_CLI_TLS_ARGS})
  fi
}

# Clear both fields before each probe. An unreachable node has an unknown role.
get_node_info() {
  local info line
  _node_role=""
  _node_run_id=""
  build_data_cli "$1"
  info=$("${_data_cli_cmd[@]}" INFO server replication 2>/dev/null) || return 0
  while IFS= read -r line; do
    case "$line" in
      role:master|role:slave) _node_role="${line#role:}" ;;
      run_id:*) _node_run_id="${line#run_id:}" ;;
    esac
  done <<< "${info//$'\r'/}"
}

verify_surviving_primary() {
  local fqdn survivors=0 masters=0
  local pod_fqdns=()
  IFS=',' read -ra pod_fqdns <<< "${VALKEY_POD_FQDN_LIST}"
  for fqdn in "${pod_fqdns[@]}"; do
    [ -z "$fqdn" ] && continue
    [ "${fqdn%%.*}" = "$leaving_name" ] && continue
    survivors=$((survivors + 1))
    get_node_info "$fqdn"
    if [ "$_node_role" = master ]; then
      masters=$((masters + 1))
    fi
  done

  if [ "$survivors" -eq 0 ]; then
    echo "ERROR: no surviving member to verify after memberLeave." >&2
  elif [ "$masters" -eq 0 ]; then
    echo "ERROR: no surviving master confirmed." >&2
  elif [ "$masters" -gt 1 ]; then
    echo "ERROR: multiple surviving masters detected." >&2
  else
    return 0
  fi
  return 1
}

# Only for topologies without a Sentinel component.
no_sentinel_safety_check() {
  case "$1" in
    slave) return 0 ;;
    master)
      echo "ERROR: cannot safely remove a master without Sentinel." >&2
      return 1 ;;
    *) verify_surviving_primary ;;
  esac
}

# A different advertised address can still point to the leaving node. Only
# trust a new primary whose run ID matches a surviving member reporting master.
sentinel_master_state() {
  local sm_host sm_info sm_runid fqdn
  local pod_fqdns=()
  sm_host=$("${s_cli[@]}" SENTINEL get-master-addr-by-name "$master_name" 2>/dev/null) || sm_host=""
  sm_host="${sm_host%%$'\n'*}"
  sm_host="${sm_host%$'\r'}"
  if [ -z "$sm_host" ] || [ "$sm_host" = "(nil)" ]; then
    echo "unknown"
    return 0
  fi

  sm_info=$("${s_cli[@]}" SENTINEL MASTER "$master_name" 2>/dev/null) || sm_info=""
  sm_runid=$(awk '/^runid$/ {if (getline > 0) print; exit}' <<< "${sm_info//$'\r'/}")
  if [ "${sm_host%%.*}" = "$leaving_name" ] ||
     { [ -n "$leaving_ip" ] && [ "$sm_host" = "$leaving_ip" ]; } ||
     { [ -n "$leaving_run_id" ] && [ "$sm_runid" = "$leaving_run_id" ]; }; then
    echo "leaving"
    return 0
  fi

  if [ -n "$sm_runid" ]; then
    IFS=',' read -ra pod_fqdns <<< "${VALKEY_POD_FQDN_LIST}"
    for fqdn in "${pod_fqdns[@]}"; do
      [ -z "$fqdn" ] && continue
      [ "${fqdn%%.*}" = "$leaving_name" ] && continue
      get_node_info "$fqdn"
      if [ "$_node_role" = master ] && [ "$_node_run_id" = "$sm_runid" ]; then
        echo "different"
        return 0
      fi
    done
  fi
  echo "unknown"
}

# Policy: never call SENTINEL RESET on member leave.
#
# SENTINEL RESET tells a sentinel to drop its known-replica AND known-sentinel
# lists and rediscover the topology via INFO replication and SENTINEL HELLO.
# The previous version of this script called RESET on every sentinel after a
# FAILOVER to "clean up the demoted master" entry from the slaves list. Two
# problems were observed in 12h smoke testing:
#
#   1) RESET temporarily zeros num-other-sentinels. Pub/sub HELLO normally
#      re-discovers other sentinels within seconds, but in roughly 17 percent
#      of master-removal scale-in runs the re-discovery did not complete in
#      time. The stuck sentinel kept reporting the deleted (pre-failover)
#      master. A slave that queried the stuck sentinel got a stale "master
#      is the deleted pod" answer and bound to a non-existent address,
#      leaving the cluster in a 1-master + 1-good-slave + 1-stuck-slave
#      topology that the cascade self-heal daemon could not repair: the
#      stuck slave's master_host pointed to a DNS-NXDOMAIN host, so the
#      daemon's remote-master-unreachable guard correctly skipped the
#      repair attempt. (Issuing REPLICAOF on stale data is the failure
#      mode the guard exists to prevent.)
#
#   2) RESET temporarily zeros num-slaves. Any pod that restarts during this
#      window may fail quorum and fall through to the heuristic bootstrap
#      path, which can create a second standalone master.
#
# The benefit RESET was buying — synchronous removal of the demoted master
# from sentinel's slaves list — is unnecessary. Sentinel naturally marks the
# deleted pod as s_down after down-after-milliseconds and excludes it from
# all quorum and election decisions. The s_down ghost entry stays visible in
# `SENTINEL slaves <master>` output (cosmetic only) until the next sentinel
# restart, which is the standard behaviour of any production Redis sentinel
# deployment.
#
# Trade-off summary:
#   - Skip RESET (this version): cosmetic ghost slave entry until sentinel
#     restart, no functional impact on failover, client routing, scale-out,
#     scale-in, or self-heal.
#   - Call RESET (previous behaviour): roughly 17 percent chance of stuck
#     slave bound to deleted master via stale sentinel answer (real
#     functional break observed in 12h smoke run R6).
member_leave_main() {
  local leaving_fqdn="${KB_LEAVE_MEMBER_POD_FQDN}"
  if [ -z "$leaving_fqdn" ]; then
    echo "ERROR: KB_LEAVE_MEMBER_POD_FQDN is not set." >&2
    return 1
  fi

  local leaving_name="${KB_LEAVE_MEMBER_POD_NAME:-${leaving_fqdn%%.*}}"
  get_node_info "$leaving_fqdn"
  local leaving_role="$_node_role" leaving_run_id="$_node_run_id"
  echo "Leaving pod: $leaving_fqdn, role: ${leaving_role:-unknown}"

  if [ -z "${SENTINEL_COMPONENT_NAME}" ]; then
    no_sentinel_safety_check "$leaving_role" || return 1
    return 0
  fi
  # Even if all Sentinels are down, a confirmed replica is safe to remove.
  [ "$leaving_role" = slave ] && return 0

  # Pick the reachable Sentinel with the highest config-epoch. A stale
  # Sentinel may have no replicas and reject or ignore a failover request.
  local sentinel_fqdn="" best_epoch=-1 s epoch
  local sentinel_fqdns=()
  IFS=',' read -ra sentinel_fqdns <<< "${SENTINEL_POD_FQDN_LIST}"
  for s in "${sentinel_fqdns[@]}"; do
    [ -z "$s" ] && continue
    build_sentinel_cli "$s"
    if "${_sentinel_cli_cmd[@]}" PING 2>/dev/null | grep -q "PONG"; then
      epoch=$("${_sentinel_cli_cmd[@]}" SENTINEL masters 2>/dev/null \
              | tr -d '\r' | awk '/^config-epoch$/ {if (getline > 0) print; exit}') || epoch=""
      epoch="${epoch:-0}"
      if [ "$epoch" -gt "$best_epoch" ]; then
        best_epoch="$epoch"
        sentinel_fqdn="$s"
      fi
    fi
  done
  if [ -z "$sentinel_fqdn" ]; then
    echo "ERROR: no reachable Sentinel and the leaving pod is not a confirmed replica." >&2
    return 1
  fi

  echo "Using sentinel $sentinel_fqdn (config-epoch=$best_epoch)"
  build_sentinel_cli "$sentinel_fqdn"
  local s_cli=("${_sentinel_cli_cmd[@]}")
  local master_name="${VALKEY_COMPONENT_NAME}" leaving_ip
  leaving_ip=$(getent hosts "$leaving_fqdn" 2>/dev/null | awk 'NR == 1 {print $1}') || leaving_ip=""

  # Switchover or an earlier execution may already have moved the primary.
  case "$(sentinel_master_state)" in
    different)
      echo "Verified a different primary. Skipping failover."
      return 0 ;;
    leaving)
      echo "Sentinel still points to the leaving pod. Triggering SENTINEL FAILOVER." ;;
    *)
      echo "ERROR: cannot verify the primary reported by Sentinel for $master_name." >&2
      return 1 ;;
  esac

  local info failover_mode failover_out attempt
  local probe=("${s_cli[@]}" --raw INFO server)
  if [ "$ut_mode" != true ]; then probe=(timeout 5 "${probe[@]}"); fi
  if ! info=$("${probe[@]}" 2>/dev/null) || ! failover_mode=$(parse_sentinel_failover_mode "$info"); then
    echo "ERROR: SENTINEL INFO server failed on $sentinel_fqdn — refusing SENTINEL FAILOVER." >&2
    return 1
  fi

  local failover=(SENTINEL FAILOVER "$master_name")
  if [ "$failover_mode" = coordinated ]; then failover+=(COORDINATED); fi
  if ! failover_out=$("${s_cli[@]}" "${failover[@]}" 2>/dev/null); then
    echo "ERROR: SENTINEL FAILOVER command failed." >&2
    return 1
  fi
  failover_out="${failover_out//$'\r'/}"
  # valkey-cli may exit successfully for protocol errors.
  if [ "$failover_out" != "OK" ]; then
    echo "ERROR: SENTINEL FAILOVER rejected — $failover_out" >&2
    return 1
  fi
  if [ "$failover_mode" = legacy ]; then
    echo "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO" >&2
  fi

  for ((attempt = 0; attempt < 10; attempt++)); do
    sleep_when_ut_mode_false 3
    if [ "$(sentinel_master_state)" = different ]; then
      echo "New primary verified."
      return 0
    fi
  done
  echo "ERROR: could not confirm a new primary after 30s." >&2
  return 1
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

load_common_library
member_leave_main
