#!/bin/bash
# switchover.sh — graceful primary promotion for the replication topology.
#
# For a targeted switchover, save the original priorities and give the
# candidate the lowest non-zero priority. Sentinel selects replicas from its
# own INFO cache. Wait for one healthy Sentinel to see the complete bias and
# send FAILOVER to that same instance. Match by run_id because advertised
# addresses (NodePort / LoadBalancer) can differ from pod FQDNs.
#
# Without a candidate, request FAILOVER from the first accepting Sentinel.
# In both cases choose COORDINATED or plain SENTINEL FAILOVER based on the
# target Sentinel's valkey_version. Verify both role changes and Sentinel
# majority commit before restoring the original priorities, even on failure.
#
# KubeBlocks injects before calling switchover:
#   KB_SWITCHOVER_ROLE            - "primary"
#   KB_SWITCHOVER_CURRENT_NAME    - pod name of the current primary
#   KB_SWITCHOVER_CURRENT_FQDN    - FQDN of the current primary
#   KB_SWITCHOVER_CANDIDATE_NAME  - target pod name (empty = "any replica")
#   KB_SWITCHOVER_CANDIDATE_FQDN  - FQDN of the target (empty = "any replica")
#
# Preserve never-promote replicas (priority 0) unless explicitly targeted.
# Only attempt to restore priorities for pods whose original values we know.

ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

set -e

port="${SERVICE_PORT:-6379}"

# replica-priority values used for the bias window (Sentinel promotes the
# replica with the LOWEST non-zero priority).
_candidate_priority=1
_other_priority=100

load_common_library() {
  # shellcheck source=/dev/null
  source /scripts/common.sh
}

build_cli() {
  local host="${1}"
  _cli=(valkey-cli --no-auth-warning -h "${host}" -p "${port}")
  if ! is_empty "${VALKEY_DEFAULT_PASSWORD}"; then
    _cli+=(-a "${VALKEY_DEFAULT_PASSWORD}")
  fi
  if ! is_empty "${VALKEY_CLI_TLS_ARGS}"; then
    # shellcheck disable=SC2206
    _cli+=(${VALKEY_CLI_TLS_ARGS})
  fi
}

sentinel_cli_for() {
  local host="${1}"
  # Resolved per call: the Sentinel port is injected at action time.
  local s_port="${SENTINEL_SERVICE_PORT:-26379}"
  _sentinel_cli=(valkey-cli --no-auth-warning -h "${host}" -p "${s_port}")
  if ! is_empty "${SENTINEL_PASSWORD}"; then
    _sentinel_cli+=(-a "${SENTINEL_PASSWORD}")
  fi
  if ! is_empty "${VALKEY_CLI_TLS_ARGS}"; then
    # shellcheck disable=SC2206
    _sentinel_cli+=(${VALKEY_CLI_TLS_ARGS})
  fi
}

# Targeted confirmation and switchover verification each set a local deadline
# for their probes. Once started, FAILOVER retains the full per-call cap.
run_with_timeout() {
  local limit=5 remaining
  if [ -n "${target_deadline:-}" ]; then
    remaining=$((target_deadline - SECONDS))
    (( remaining > 0 )) || return 124
    if (( remaining < limit )); then limit=$remaining; fi
  fi
  if [ "$ut_mode" = true ]; then
    "$@"
  else
    timeout "$limit" "$@"
  fi
}

get_info_field() {
  local output
  build_cli "$1"
  output=$(run_with_timeout "${_cli[@]}" --raw INFO "$2" 2>/dev/null) || return 1
  awk -v prefix="$3:" '
    /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM)( |$))/ { bad = 1 }
    index($0, prefix) == 1 { value = substr($0, length(prefix) + 1); matches++ }
    END {
      if (bad || matches != 1 || value == "") exit 1
      print value
    }
  ' <<< "${output//$'\r'/}"
}

get_run_id() {
  local id attempt max_attempts="${2:-3}"
  for attempt in 1 2 3; do
    if id=$(get_info_field "$1" server run_id) && [[ $id =~ ^[[:xdigit:]]+$ ]]; then
      echo "$id"
      return 0
    fi
    [ "$attempt" = "$max_attempts" ] && break
    if [ -n "${target_deadline:-}" ] && (( SECONDS >= target_deadline )); then break; fi
    sleep_when_ut_mode_false 1
  done
  return 1
}

# ── environment / role helpers ───────────────────────────────────────────────

# check_environment_exist — the action is a no-op for a single-replica
# component (there is nothing to fail over to) and for any role but primary.
check_environment_exist() {
  if ! is_empty "${COMPONENT_REPLICAS}" && [ "${COMPONENT_REPLICAS}" -lt 2 ]; then
    echo "component has ${COMPONENT_REPLICAS} replica(s) — nothing to switch over, exiting."
    exit 0
  fi
  if [ "${KB_SWITCHOVER_ROLE}" != "primary" ]; then
    echo "switchover not for primary role (got '${KB_SWITCHOVER_ROLE}') — exiting."
    exit 0
  fi
}

# valkey_role <fqdn> — "master" / "slave" from the pod itself, empty when the
# pod cannot be reached or has not answered yet.
valkey_role() {
  get_info_field "$1" replication role
}

# valkey_kernel_status — scan every pod and print the FQDN of the single
# master.  Fails when there is no master or more than one (split brain).
valkey_kernel_status() {
  local -a pod_fqdns=()
  local fqdn role master="" unreachable=0
  IFS=',' read -ra pod_fqdns <<< "${VALKEY_POD_FQDN_LIST}"
  for fqdn in "${pod_fqdns[@]}"; do
    [ -n "${fqdn}" ] || continue
    role=$(valkey_role "${fqdn}") || true
    if is_empty "${role}"; then
      unreachable=$((unreachable + 1))
      continue
    fi
    if [ "${role}" = "master" ]; then
      if ! is_empty "${master}"; then
        echo "ERROR: multiple primaries detected: ${master} and ${fqdn}" >&2
        return 1
      fi
      master="${fqdn}"
    fi
  done
  if is_empty "${master}"; then
    echo "ERROR: no primary found (${unreachable} pod(s) unreachable)" >&2
    return 1
  fi
  echo "${master}"
}

# pod_fqdns_with_candidate <candidate_fqdn> — VALKEY_POD_FQDN_LIST is rendered
# into the pod environment at pod creation time, so after a scale-out the old
# pods still carry a list without the fresh candidate.  KB_SWITCHOVER_*_FQDN is
# injected at action time, so append it when it is missing.
pod_fqdns_with_candidate() {
  local candidate_fqdn="${1}"
  local result="${VALKEY_POD_FQDN_LIST:-}"
  if is_empty "${candidate_fqdn}"; then
    echo "${result}"
    return 0
  fi

  local candidate_pod="${candidate_fqdn%%.*}"
  local fqdn
  IFS=',' read -ra pod_fqdns <<< "${result}"
  for fqdn in "${pod_fqdns[@]}"; do
    [ "${fqdn%%.*}" = "${candidate_pod}" ] && echo "${result}" && return 0
  done

  if is_empty "${result}"; then
    echo "${candidate_fqdn}"
  else
    echo "${result},${candidate_fqdn}"
  fi
}

# ── replica-priority bias ────────────────────────────────────────────────────

_orig_prio_fqdns=()
_orig_prio_values=()
_biased_indices=()

get_replica_priority() {
  local output
  build_cli "$1"
  output=$(run_with_timeout "${_cli[@]}" --raw CONFIG GET replica-priority 2>/dev/null) || return 1
  output="${output//$'\r'/}"
  [[ $output =~ ^replica-priority$'\n'([0-9]+)$ ]] || return 1
  echo "${BASH_REMATCH[1]}"
}

# _do_set_replica_priority <fqdn> <prio> — CONFIG SET with an explicit answer
# check (valkey-cli exits 0 even for protocol errors).
_do_set_replica_priority() {
  local fqdn="${1}" prio="${2}"
  local output
  build_cli "${fqdn}"
  if ! output=$(run_with_timeout "${_cli[@]}" CONFIG SET replica-priority "${prio}" 2>/dev/null); then
    echo "WARNING: CONFIG SET replica-priority ${prio} on ${fqdn} failed" >&2
    return 1
  fi
  output="${output//$'\r'/}"
  if [ "${output}" = "OK" ]; then
    return 0
  fi
  echo "WARNING: CONFIG SET replica-priority ${prio} on ${fqdn} returned: ${output:-<empty>}" >&2
  return 1
}

set_replica_priority() {
  local fqdn="${1}" prio="${2}"
  call_func_with_retry 3 3 _do_set_replica_priority "${fqdn}" "${prio}"
}

# Only bias pods whose original priorities can be restored. A stale pod list
# after scale-in can include deleted peers. Sentinel must still account for
# every replica it knows about, regardless of which peers responded here.
capture_replica_priorities() {
  local candidate_fqdn="${2:-${KB_SWITCHOVER_CANDIDATE_FQDN:-}}"
  local current_fqdn="${3:-${KB_SWITCHOVER_CURRENT_FQDN:-}}"
  local candidate_pod="${candidate_fqdn%%.*}" current_pod="${current_fqdn%%.*}"
  local fqdn prio pods=() captured_current=false captured_candidate=false
  _orig_prio_fqdns=()
  _orig_prio_values=()
  _biased_indices=()
  IFS=',' read -ra pods <<< "$1"
  for fqdn in "${pods[@]}"; do
    [ -n "$fqdn" ] || continue
    if ! prio=$(get_replica_priority "$fqdn") || ! [[ $prio =~ ^(0|[1-9][0-9]*)$ ]]; then
      if [ "${fqdn%%.*}" = "$candidate_pod" ] || [ "${fqdn%%.*}" = "$current_pod" ]; then
        echo "ERROR: could not capture replica-priority on $fqdn" >&2
        return 1
      fi
      echo "WARNING: skipping unreachable or scaled-in pod $fqdn with unknown replica-priority" >&2
      continue
    fi
    if [ "${fqdn%%.*}" = "$candidate_pod" ]; then captured_candidate=true; fi
    if [ "${fqdn%%.*}" = "$current_pod" ]; then captured_current=true; fi
    _orig_prio_fqdns+=("$fqdn")
    _orig_prio_values+=("$prio")
  done
  if [ "$captured_candidate" != true ] || [ "$captured_current" != true ]; then
    echo "ERROR: missing original replica-priority for candidate or current primary" >&2
    return 1
  fi
}

# Only restore pods we tried to bias. A timed-out SET can still have taken effect.
restore_replica_priorities() {
  local i
  [ "${#_biased_indices[@]}" -gt 0 ] || return 0
  echo "Restoring replica-priorities..."
  for i in "${_biased_indices[@]}"; do
    set_replica_priority "${_orig_prio_fqdns[i]}" "${_orig_prio_values[i]}" ||
      echo "WARNING: failed to restore replica-priority on ${_orig_prio_fqdns[i]}" >&2
  done
}

# bias_replica_priorities <candidate_fqdn> <csv fqdns>
# Keep the list argument for callers, but only bias pods with known priorities.
bias_replica_priorities() {
  local candidate_fqdn="$1" i fqdn priority
  [ "${#_orig_prio_fqdns[@]}" -gt 0 ] || return 1
  for i in "${!_orig_prio_fqdns[@]}"; do
    fqdn="${_orig_prio_fqdns[i]}"
    if [ "${fqdn%%.*}" = "${candidate_fqdn%%.*}" ]; then
      if [ "${_orig_prio_values[i]}" = 0 ]; then
        echo "WARNING: candidate $fqdn has replica-priority=0 (never-promote); an explicit targeted switchover overrides it for this operation." >&2
      fi
      priority=$_candidate_priority
    elif [ "${_orig_prio_values[i]}" = 0 ]; then
      echo "Preserving never-promote replica-priority=0 on $fqdn (bias skipped)."
      continue
    else
      priority=$_other_priority
    fi

    _biased_indices+=("$i")
    if ! set_replica_priority "$fqdn" "$priority"; then
      echo "ERROR: failed to apply the replica-priority bias on $fqdn — aborting switchover" >&2
      return 1
    fi
  done
}

# ── Sentinel failover ────────────────────────────────────────────────────────

parse_sentinel_master_meta() {
  awk '
    NR % 2 { key = $0; next }
    {
      if (key !~ /^[a-z][a-z0-9-]*$/ || key in meta || $0 ~ /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM)( |$))/) bad = 1
      meta[key] = $0
    }
    END {
      if (bad || NR % 2) exit 1
      if (("," meta["flags"] ",") ~ /,failover_in_progress,/) exit 2
      if (!("down-after-milliseconds" in meta)) meta["down-after-milliseconds"] = 10000
      # Require a healthy master. sentinelSelectReplica allows INFO up to
      # 30000ms old unless the master is s_down, when it allows only 5000ms.
      if (meta["flags"] != "master" || meta["num-slaves"] !~ /^[1-9][0-9]*$/ ||
          meta["down-after-milliseconds"] !~ /^[1-9][0-9]*$/) exit 1
      print meta["num-slaves"], meta["down-after-milliseconds"]
    }
  ' <<< "${1//$'\r'/}"
}

# After +switch-master, runid can be empty until the next primary INFO.
# Stale replica entries left by scale-in do not affect the primary identity.
parse_sentinel_master_committed() {
  awk -v expected="$2" '
    NR % 2 { key = $0; next }
    key == "flags" { flags = $0; seen_flags++ }
    key == "runid" { runid = $0; seen_runid++ }
    END {
      if (NR < 2 || NR % 2 || expected == "" || seen_flags != 1 || seen_runid != 1) exit 1
      if (flags != "master" || runid !~ /^[[:xdigit:]]+$/ || "id:" runid != "id:" expected) exit 1
    }
  ' <<< "${1//$'\r'/}"
}

confirm_sentinel_master_quorum() {
  local expected_id="$1" new_master_fqdn="$2" configured=() sentinel_fqdns=()
  local s_fqdn master total quorum confirmed=0
  IFS=',' read -ra configured <<< "${SENTINEL_POD_FQDN_LIST:-}"
  for s_fqdn in "${configured[@]}"; do
    [ -n "$s_fqdn" ] || continue
    sentinel_fqdns+=("$s_fqdn")
  done
  total="${#sentinel_fqdns[@]}"
  if [ "$total" -eq 0 ]; then
    echo "WARNING: no configured Sentinels available to confirm new primary ${new_master_fqdn}" >&2
    return 1
  fi
  quorum=$(( total / 2 + 1 ))
  for s_fqdn in "${sentinel_fqdns[@]}"; do
    if [ -n "${target_deadline:-}" ] && (( SECONDS >= target_deadline )); then break; fi
    sentinel_cli_for "$s_fqdn"
    master=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL MASTER "$VALKEY_COMPONENT_NAME" 2>/dev/null) || continue
    if parse_sentinel_master_committed "$master" "$expected_id"; then
      confirmed=$((confirmed + 1))
      if (( confirmed >= quorum )); then return 0; fi
    fi
  done
  echo "Waiting for Sentinel quorum to commit ${new_master_fqdn} (${confirmed}/${total}, need ${quorum})"
  return 1
}

check_sentinel_priority_ready() {
  local sentinel="$1" candidate_id="$2" master meta count down_after replicas
  sentinel_cli_for "$sentinel"
  master=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL MASTER "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1
  meta=$(parse_sentinel_master_meta "$master") || return $?
  read -r count down_after <<< "$meta"
  replicas=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL REPLICAS "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1

  # Raw REPLICAS is a flat list of key/value pairs. Only "name" delimits
  # records. Advertised addresses need not resemble the candidate DNS name.
  awk -v candidate="$candidate_id" -v expected="$count" -v down_after="$down_after" -v sentinel="$sentinel" '
    BEGIN {
      # Leave 2s below the Sentinel limits (5 x 1000ms for ping, 3 x 10000ms for INFO).
      max_ping_ms = 3000
      max_info_ms = 28000
    }
    function valid_replica(    is_candidate, priority) {
      if (!("runid" in field)) return 0
      # Count even ineligible matches, regardless of the order of stale entries.
      is_candidate = ("id:" field["runid"] == "id:" candidate)
      if (is_candidate) found++
      priority = field["slave-priority"]
      if (field["name"] == "" || seen["n:" field["name"]]++ ||
          priority !~ /^[0-9]+$/ || field["flags"] == "" || field["master-link-status"] == "" ||
          field["info-refresh"] !~ /^[0-9]+$/ || field["last-ping-reply"] !~ /^[0-9]+$/ ||
          field["last-ok-ping-reply"] !~ /^[0-9]+$/) return 0

      if (!is_candidate) {
        # After IP reuse several names can point to the same non-candidate.
        if (!(priority == 0 || priority > 1)) return 0
        if (field["runid"] == "") return ("," field["flags"] ",") ~ /,(s_down|o_down),/
        return field["runid"] ~ /^[[:xdigit:]]+$/
      }

      return (priority == 1 && field["flags"] == "slave" && field["master-link-status"] == "ok" &&
              field["info-refresh"] + 0 < down_after && field["info-refresh"] + 0 < max_info_ms &&
              field["last-ping-reply"] + 0 <= max_ping_ms && field["last-ok-ping-reply"] + 0 <= max_ping_ms)
    }
    NR % 2 { key = $0; next }
    {
      if (key == "name") {
        if (records && !valid_replica()) bad = 1
        for (k in field) delete field[k]
        records++
      }
      if (!records || key !~ /^[a-z][a-z0-9-]*$/ || key in field ||
          $0 ~ /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM)( |$))/) { fatal = 1; exit }
      field[key] = $0
    }
    END {
      if (records && !fatal && !(NR % 2) && !valid_replica()) bad = 1
      if (found > 1) {
        printf "WARNING: %s lists candidate runid %s on multiple replicas; stale entries need SENTINEL RESET\n", sentinel, candidate > "/dev/stderr"
      }
      if (fatal || bad || NR % 2) exit 1
      if (records != expected) {
        printf "WARNING: %s reports %d replicas but lists %d\n", sentinel, expected, records > "/dev/stderr"
        exit 1
      }
      if (found != 1) exit 1
    }
  ' <<< "${replicas//$'\r'/}" || return 1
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

# Cache successful probes in the calling switchover only. An unavailable
# Sentinel can be probed again on the next pass.
sentinel_failover_mode() {
  local s_fqdn="$1" i info
  for i in "${!_sentinel_ver_fqdns[@]}"; do
    if [ "${_sentinel_ver_fqdns[i]}" = "$s_fqdn" ]; then
      _failover_mode="${_sentinel_ver_modes[i]}"
      return 0
    fi
  done
  sentinel_cli_for "$s_fqdn"
  info=$(run_with_timeout "${_sentinel_cli[@]}" --raw INFO server 2>/dev/null) || return 1
  _failover_mode=$(parse_sentinel_failover_mode "$info") || return 1
  _sentinel_ver_fqdns+=("$s_fqdn")
  _sentinel_ver_modes+=("$_failover_mode")
}

# A Sentinel can accept FAILOVER in TILT without advancing it. Probe on every pass.
# Return 0 to check readiness, 1 to skip, or 2 if a failover is already in progress.
check_sentinel_not_tilted() {
  local info awk_rc master_reply meta_rc
  sentinel_cli_for "$1"
  info=$(run_with_timeout "${_sentinel_cli[@]}" --raw INFO sentinel 2>/dev/null) || return 1
  awk_rc=0
  awk '
    { sub(/\r$/, "") }
    /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM|LOADING|BUSY|MASTERDOWN)( |$))/ { bad = 1 }
    /^sentinel_tilt:/ { matches++; field = $0 }
    END {
      if (bad || matches != 1) exit 1
      if (field == "sentinel_tilt:0") exit 0
      if (field ~ /^sentinel_tilt:[1-9][0-9]*$/) exit 2
      exit 1
    }
  ' <<< "$info" || awk_rc=$?
  [ "$awk_rc" -eq 0 ] && return 0
  [ "$awk_rc" -eq 2 ] || return 1

  # A Sentinel may have accepted FAILOVER just before entering TILT.
  if master_reply=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL MASTER "$VALKEY_COMPONENT_NAME" 2>/dev/null); then
    meta_rc=0
    parse_sentinel_master_meta "$master_reply" >/dev/null || meta_rc=$?
    [ "$meta_rc" -eq 2 ] && return 2
  fi
  echo "WARNING: Sentinel $1 is in TILT, skipping" >&2
  return 1
}

# execute_sentinel_failover [master_name] [target_sentinel_fqdn]
# With a target, let the caller confirm another Sentinel before retrying.
# Return 0 if accepted, 1 if rejected or never sent, 2 if unknown or in progress.
execute_sentinel_failover() {
  # Check the deadline before dispatch and allow the full 5s for the reply.
  local deadline="${target_deadline:-}" target_deadline=""
  local master_name="${1:-${VALKEY_COMPONENT_NAME}}"
  local _sentinel_ver_fqdns=("${_sentinel_ver_fqdns[@]}") _sentinel_ver_modes=("${_sentinel_ver_modes[@]}") _failover_mode=""
  local -a sentinel_fqdns=()
  local s_fqdn output rc
  local inprog_re='^(\(error\) )?-?INPROG'
  if [ "$#" -gt 1 ]; then
    sentinel_fqdns=("$2")
  else
    IFS=',' read -ra sentinel_fqdns <<< "$SENTINEL_POD_FQDN_LIST"
  fi
  for s_fqdn in "${sentinel_fqdns[@]}"; do
    [ -n "${s_fqdn}" ] || continue
    target_deadline="$deadline"
    sentinel_failover_mode "$s_fqdn" || continue
    sentinel_cli_for "$s_fqdn"
    if [ -n "$deadline" ] && (( SECONDS >= deadline )); then return 1; fi
    target_deadline=""
    rc=0
    if [ "$_failover_mode" = coordinated ]; then
      output=$(run_with_timeout "${_sentinel_cli[@]}" SENTINEL FAILOVER "$master_name" COORDINATED 2>/dev/null) || rc=$?
    else
      output=$(run_with_timeout "${_sentinel_cli[@]}" SENTINEL FAILOVER "$master_name" 2>/dev/null) || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
      echo "WARNING: Sentinel FAILOVER on $s_fqdn returned no reply (exit $rc); outcome unknown, not dispatching to another Sentinel" >&2
      return 2
    fi
    output="${output//$'\r'/}"
    if [ "$output" = "OK" ]; then
      if [ "$_failover_mode" = legacy ]; then
        echo "WARNING: Sentinel FAILOVER mode=legacy: acknowledged writes during switchover are bounded by async replication RPO" >&2
      fi
      echo "Sentinel FAILOVER accepted by $s_fqdn (mode=$_failover_mode)"
      return 0
    fi
    if [[ $output =~ $inprog_re ]]; then
      echo "WARNING: failover already in progress on $s_fqdn; not dispatching to another Sentinel" >&2
      return 2
    fi
    echo "WARNING: Sentinel FAILOVER rejected by $s_fqdn: $output" >&2
  done
  if [ "$#" -lt 2 ]; then
    echo "ERROR: all Sentinel FAILOVER attempts failed" >&2
  fi
  return 1
}

monotonic_cs() {
  local uptime
  read -r uptime _ < /proc/uptime || return 1
  [[ $uptime =~ ^([0-9]+)\.([0-9]{2})$ ]] || return 1
  echo "$((10#${BASH_REMATCH[1]}${BASH_REMATCH[2]}))"
}

wait_and_execute_targeted_failover() {
  local candidate="$1" candidate_id="$2" live_id priority sentinel sentinel_fqdns=() rc
  local target_deadline=$((SECONDS + 30))
  # Ping age + snapshot and rechecks + dispatch margin: 3000 + 1500 + 500 = 5000ms.
  local snapshot_cs now_cs max_snapshot_age_cs=150
  local _sentinel_ver_fqdns=() _sentinel_ver_modes=() _failover_mode=""
  IFS=',' read -ra sentinel_fqdns <<< "$SENTINEL_POD_FQDN_LIST"

  while (( SECONDS < target_deadline )); do
    if ! live_id=$(get_run_id "$candidate") || [ "$live_id" != "$candidate_id" ]; then
      echo "ERROR: candidate $candidate run_id changed or unavailable during switchover" >&2
      return 1
    fi
    for sentinel in "${sentinel_fqdns[@]}"; do
      [ -n "$sentinel" ] || continue
      (( SECONDS < target_deadline )) || break
      sentinel_failover_mode "$sentinel" || continue
      rc=0
      check_sentinel_not_tilted "$sentinel" || rc=$?
      if [ "$rc" -eq 2 ]; then
        echo "WARNING: failover already in progress on $sentinel; not dispatching, verifying data plane" >&2
        return 0
      fi
      [ "$rc" -eq 0 ] || continue
      snapshot_cs=$(monotonic_cs) || {
        echo "ERROR: could not read the monotonic clock" >&2
        return 1
      }
      check_sentinel_priority_ready "$sentinel" "$candidate_id" || rc=$?
      if [ "$rc" -eq 2 ]; then
        echo "WARNING: failover already in progress on $sentinel; not dispatching, verifying data plane" >&2
        return 0
      fi
      [ "$rc" -eq 0 ] || continue

      # Never hold a confirmed snapshot across an INFO retry. On a transient
      # error start with a new snapshot and recheck both live values.
      live_id=$(get_run_id "$candidate" 1) || continue
      if [ "$live_id" != "$candidate_id" ] ||
         ! priority=$(get_replica_priority "$candidate") || [ "$priority" != 1 ]; then
        echo "ERROR: candidate $candidate priority or run_id changed or unavailable before FAILOVER" >&2
        return 1
      fi
      now_cs=$(monotonic_cs) || {
        echo "ERROR: could not read the monotonic clock" >&2
        return 1
      }
      if (( now_cs - snapshot_cs > max_snapshot_age_cs )); then
        echo "WARNING: snapshot from $sentinel is $(((now_cs - snapshot_cs) * 10))ms old; fetching a new one before FAILOVER" >&2
        continue
      fi
      (( SECONDS < target_deadline )) || break
      rc=0
      execute_sentinel_failover "$VALKEY_COMPONENT_NAME" "$sentinel" || rc=$?
      if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then return 0; fi
    done
    (( SECONDS < target_deadline )) || break
    sleep_when_ut_mode_false 1
  done

  echo "ERROR: no Sentinel confirmed and accepted targeted FAILOVER for $candidate within 30s" >&2
  return 1
}

# ── switchover verification ──────────────────────────────────────────────────

# check_switchover_result <expected_fqdn> <initial_master_fqdn>
# Wait for the requested candidate (or a unique new primary) to report master
# and the old primary to report slave, then confirm a Sentinel majority.
check_switchover_result() {
  local expected_fqdn="${1}" initial_master="${2}"
  local max_wait=300 wait_interval=5 remaining
  local deadline=$((SECONDS + max_wait))
  local target_deadline=$deadline fqdn role new_master new_master_id pod_fqdns=()
  local candidate_pod="${expected_fqdn%%.*}"
  local initial_pod="${initial_master%%.*}"

  while (( SECONDS < deadline )); do
    new_master=""
    IFS=',' read -ra pod_fqdns <<< "$(pod_fqdns_with_candidate "${expected_fqdn}")"
    for fqdn in "${pod_fqdns[@]}"; do
      (( SECONDS < deadline )) || break 2
      [ -n "${fqdn}" ] || continue
      # Probe the old primary only after finding a new one.
      [ "${fqdn%%.*}" != "$initial_pod" ] || continue
      role=$(valkey_role "${fqdn}") || continue
      [ "${role}" = "master" ] || continue

      if [ -n "$expected_fqdn" ]; then
        if [ "${fqdn%%.*}" != "$candidate_pod" ]; then
          echo "Waiting for ${expected_fqdn} to be promoted (current primary: ${fqdn})..."
        else
          new_master="${fqdn}"
        fi
        break
      fi
      if [ -n "$new_master" ]; then
        echo "ERROR: multiple primaries detected: ${new_master} and ${fqdn}" >&2
        return 1
      fi
      new_master="${fqdn}"
    done

    if [ -n "$new_master" ]; then
      (( SECONDS < deadline )) || break
      if [ -n "$initial_master" ] && { ! role=$(valkey_role "$initial_master") || [ "$role" != slave ]; }; then
        echo "Waiting for old primary $initial_master to step down"
      elif ! new_master_id=$(get_run_id "${new_master}" 1); then
        echo "Waiting for new primary ${new_master} run_id"
      elif confirm_sentinel_master_quorum "${new_master_id}" "${new_master}"; then
        if [ -n "$expected_fqdn" ]; then
          echo "Switchover successful: ${new_master} is now the primary."
        else
          echo "Switchover successful: new primary is ${new_master}."
        fi
        return 0
      fi
    fi

    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    sleep_when_ut_mode_false "$((remaining < wait_interval ? remaining : wait_interval))"
  done

  if ! is_empty "${expected_fqdn}"; then
    echo "ERROR: switchover verification failed — ${expected_fqdn} is not the primary after ${max_wait}s" >&2
  else
    echo "ERROR: switchover verification failed — no new primary after ${max_wait}s" >&2
  fi
  return 1
}

# ── switchover flows ─────────────────────────────────────────────────────────

switchover_with_candidate() {
  local candidate_fqdn="${1}"

  # Pre-check: the candidate must currently be a slave.  An unreachable
  # candidate aborts too — biasing and failing over blind would just waste the
  # whole budget and leave the topology unverified.
  local candidate_role="" _i
  for _i in 1 2 3; do
    candidate_role=$(valkey_role "${candidate_fqdn}") || true
    ! is_empty "${candidate_role}" && break
    sleep_when_ut_mode_false 1
  done
  if is_empty "${candidate_role}"; then
    echo "ERROR: could not determine the role of ${candidate_fqdn} after retries — aborting targeted switchover" >&2
    return 1
  fi
  if [ "${candidate_role}" = "master" ]; then
    # A retry can observe the promotion before demotion or Sentinel commit.
    local initial_master_fqdn=""
    if [ -n "${KB_SWITCHOVER_CURRENT_FQDN:-}" ] && [ "${KB_SWITCHOVER_CURRENT_FQDN%%.*}" != "${candidate_fqdn%%.*}" ]; then
      initial_master_fqdn="$KB_SWITCHOVER_CURRENT_FQDN"
    fi
    check_switchover_result "$candidate_fqdn" "$initial_master_fqdn" || return $?
    echo "Candidate ${candidate_fqdn} is already the primary — switchover target achieved (idempotent)."
    return 0
  fi
  if [ "${candidate_role}" != "slave" ]; then
    echo "ERROR: candidate ${candidate_fqdn} has role='${candidate_role}', expected 'slave' — aborting switchover" >&2
    return 1
  fi

  local candidate_id
  if ! candidate_id=$(get_run_id "$candidate_fqdn"); then
    echo "ERROR: could not determine candidate run_id on $candidate_fqdn" >&2
    return 1
  fi

  local initial_master
  initial_master=$(valkey_kernel_status) || return 1

  local all_fqdns_csv
  all_fqdns_csv="$(pod_fqdns_with_candidate "${candidate_fqdn}")"
  capture_replica_priorities "$all_fqdns_csv" "$candidate_fqdn" "$initial_master" || return 1

  echo "Biasing Sentinel toward candidate ${candidate_fqdn} (candidate=${_candidate_priority}, others=${_other_priority})..."
  if ! bias_replica_priorities "${candidate_fqdn}" "${all_fqdns_csv}"; then
    restore_replica_priorities
    return 1
  fi

  if ! wait_and_execute_targeted_failover "$candidate_fqdn" "$candidate_id"; then
    restore_replica_priorities
    return 1
  fi

  # Restore only AFTER the new primary is confirmed: FAILOVER returning OK means
  # the command was accepted, not that the promotion happened.  Equalising the
  # priorities before the promotion would let Sentinel pick by offset/run_id
  # instead of the requested candidate.
  local rc=0
  check_switchover_result "${candidate_fqdn}" "${initial_master}" || rc=$?
  restore_replica_priorities
  return "${rc}"
}

# Check the same Sentinel that will choose the replica. Return 2 to verify
# an ongoing failover, 1 to retry, or 0 to dispatch without changing priorities.
check_sentinel_untargeted_ready() {
  local sentinel="$1" primary_fqdn="$2" master meta count info replicas
  sentinel_cli_for "$sentinel"
  master=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL MASTER "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1
  meta=$(parse_sentinel_master_meta "$master") || return $?
  read -r count _ <<< "$meta"
  [ -n "$primary_fqdn" ] || return 1
  build_cli "$primary_fqdn"
  info=$(run_with_timeout "${_cli[@]}" --raw INFO replication 2>/dev/null) || return 1
  replicas=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL REPLICAS "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1

  # Sentinel learns advertised addresses from the primary. Its live list
  # reflects scaling even when the original pod environment is stale.
  PRIMARY_INFO="${info//$'\r'/}" awk -v sentinel="$sentinel" -v expected="$count" '
    BEGIN {
      n = split(ENVIRON["PRIMARY_INFO"], lines, "\n")
      for (i = 1; i <= n; i++) {
        if (lines[i] ~ /^(\(error\) |[-]?(ERR|NOAUTH|NOPERM)( |$))/) bad_info = 1
        if (lines[i] ~ /^role:/) { role = substr(lines[i], 6); roles++ }
        if (lines[i] !~ /^slave[0-9]+:ip=/) continue
        ip = port = ""
        fields = split(substr(lines[i], index(lines[i], ":") + 1), parts, ",")
        for (j = 1; j <= fields; j++) {
          if (parts[j] ~ /^ip=/) ip = substr(parts[j], 4)
          if (parts[j] ~ /^port=/) port = substr(parts[j], 6)
        }
        if (ip != "" && port ~ /^[1-9][0-9]*$/)
          live_slaves[(index(ip, ":") && ip !~ /^\[/ ? "[" ip "]:" : ip ":") port] = 1
      }
      if (bad_info || roles != 1) { bad = 1; exit }
      if (role == "slave") { stepped_down = 1; exit }
      if (role != "master") { bad = 1; exit }
    }
    NR % 2 { key = $0; next }
    {
      if (key == "name") {
        records++
        if ($0 == "" || seen[$0]++) bad = 1
      }
      if (!records || (records, key) in rec) { bad = 1; exit }
      rec[records, key] = $0
    }
    END {
      if (stepped_down) exit 2
      if (bad || NR % 2) exit 1
      if (records != expected) {
        printf "WARNING: %s reports %d replicas but lists %d\n", sentinel, expected, records > "/dev/stderr"
        exit 1
      }
      for (r = 1; r <= records; r++) {
        id = rec[r, "runid"]; prio = rec[r, "slave-priority"]; flags = rec[r, "flags"]
        down = ("," flags ",") ~ /,(s_down|o_down),/
        if (flags == "" || prio !~ /^[0-9]+$/ || (!down && id !~ /^[[:xdigit:]]+$/)) exit 1
        if (!down) id_count[id]++
      }
      for (r = 1; r <= records; r++) {
        id = rec[r, "runid"]; prio = rec[r, "slave-priority"]; flags = rec[r, "flags"]
        if (("," flags ",") ~ /,(s_down|o_down),/ || prio + 0 == 0) continue
        link = rec[r, "master-link-status"]
        if (id_count[id] > 1 || !(rec[r, "name"] in live_slaves)) {
          printf "WARNING: %s reports aliased replica %s (runid %s); waiting for Sentinel prune\n", sentinel, rec[r, "name"], id > "/dev/stderr"
          exit 1
        }
        if (flags == "slave" && rec[r, "role-reported"] == "slave" && link == "ok") ready++
      }
      if (!ready) exit 1
    }
  ' <<< "${replicas//$'\r'/}" || return $?
}

wait_and_execute_untargeted_failover() {
  local primary_fqdn="${1:-}" target_deadline=$((SECONDS + 45)) sentinel rc fqdn role pods=() sentinel_fqdns=()
  local _sentinel_ver_fqdns=() _sentinel_ver_modes=() _failover_mode=""
  IFS=',' read -ra sentinel_fqdns <<< "$SENTINEL_POD_FQDN_LIST"
  while (( SECONDS < target_deadline )); do
    if [ -z "$primary_fqdn" ]; then
      IFS=',' read -ra pods <<< "$VALKEY_POD_FQDN_LIST"
      for fqdn in "${pods[@]}"; do
        (( SECONDS < target_deadline )) || break
        [ -n "$fqdn" ] || continue
        role=$(valkey_role "$fqdn") || continue
        if [ "$role" = master ]; then primary_fqdn=$fqdn; break; fi
      done
    fi
    for sentinel in "${sentinel_fqdns[@]}"; do
      (( SECONDS < target_deadline )) || break 2
      [ -n "$sentinel" ] || continue
      sentinel_failover_mode "$sentinel" || continue
      rc=0
      check_sentinel_not_tilted "$sentinel" || rc=$?
      [ "$rc" -eq 2 ] && return 0
      [ "$rc" -eq 0 ] || continue
      check_sentinel_untargeted_ready "$sentinel" "$primary_fqdn" || rc=$?
      [ "$rc" -eq 2 ] && return 0
      [ "$rc" -eq 0 ] || continue
      execute_sentinel_failover "$VALKEY_COMPONENT_NAME" "$sentinel" || rc=$?
      if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then return 0; fi
    done
    (( SECONDS < target_deadline )) || break
    sleep_when_ut_mode_false 1
  done
  echo "ERROR: no Sentinel without aliased replicas confirmed and accepted untargeted FAILOVER within 45s" >&2
  return 1
}

switchover_without_candidate() {
  local initial_master old_role
  # On a retry, discovering the new primary first could trigger a second failover.
  if [ -n "${KB_SWITCHOVER_CURRENT_FQDN:-}" ] &&
    old_role=$(valkey_role "$KB_SWITCHOVER_CURRENT_FQDN") && [ "$old_role" = slave ]; then
    echo "Old primary $KB_SWITCHOVER_CURRENT_FQDN already stepped down; verifying without dispatch"
    check_switchover_result "" "$KB_SWITCHOVER_CURRENT_FQDN" || return $?
    return 0
  fi

  initial_master=$(valkey_kernel_status) || return 1
  if [ -n "${KB_SWITCHOVER_CURRENT_FQDN:-}" ] &&
    [ "${initial_master%%.*}" != "${KB_SWITCHOVER_CURRENT_FQDN%%.*}" ]; then
    echo "Primary already moved from $KB_SWITCHOVER_CURRENT_FQDN to $initial_master; verifying without dispatch"
    check_switchover_result "" "$KB_SWITCHOVER_CURRENT_FQDN" || return $?
    return 0
  fi

  wait_and_execute_untargeted_failover "$initial_master" || return 1

  # Any new primary suffices, even if the FAILOVER reply was lost.
  check_switchover_result "" "${initial_master}"
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

# ── main ─────────────────────────────────────────────────────────────────────
load_common_library

check_environment_exist

if ! is_empty "${SENTINEL_COMPONENT_NAME}" && ! is_empty "${SENTINEL_POD_FQDN_LIST}"; then
  if is_empty "${KB_SWITCHOVER_CANDIDATE_FQDN}"; then
    switchover_without_candidate || exit 1
  else
    switchover_with_candidate "${KB_SWITCHOVER_CANDIDATE_FQDN}" || exit 1
  fi
  echo "Sentinel switchover complete."
  exit 0
fi

# No Sentinel: there is no HA coordinator that can prove the new primary and
# the replica routing converged, so fail closed instead of promoting blindly.
echo "ERROR: switchover is unsupported without Sentinel; refusing manual best-effort promotion." >&2
exit 1
