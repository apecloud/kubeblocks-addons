#!/bin/bash
# switchover.sh — graceful primary promotion for replication topology.
#
# KubeBlocks injects before calling switchover:
#   KB_SWITCHOVER_ROLE            - "primary"
#   KB_SWITCHOVER_CURRENT_NAME    - pod name of the current primary
#   KB_SWITCHOVER_CURRENT_FQDN   - FQDN of the current primary
#   KB_SWITCHOVER_CANDIDATE_NAME  - target pod name (empty = "any replica")
#   KB_SWITCHOVER_CANDIDATE_FQDN  - FQDN of the target (empty = "any replica")
#
# When Sentinel is present (SENTINEL_COMPONENT_NAME is set):
#   Choose COORDINATED or plain SENTINEL FAILOVER based on the target
#   Sentinel's valkey_version. If no candidate is requested, first select
#   a replica with a unique identity. Bias Sentinel toward the chosen target
#   by setting its replica-priority to 1 (highest).
#
# When Sentinel is absent:
#   Fail closed. Valkey standalone/no-Sentinel topology has no HA coordinator
#   that can prove the new primary and replica routing converged.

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

# Targeted snapshot checks and live rechecks share a deadline. Data-plane
# verification sets its own deadline. Once started, FAILOVER gets the full 5s.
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

get_role() {
  get_info_field "$1" replication role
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

pod_fqdns_with_candidate() {
  # The pod list can omit a new candidate after scale-out or the departing
  # primary during scale-in. Append missing pods using their action-time FQDNs.
  local result="${VALKEY_POD_FQDN_LIST:-}"
  local extra_fqdn fqdn pod_fqdns=()
  for extra_fqdn in "$@"; do
    is_empty "${extra_fqdn}" && continue
    IFS=',' read -ra pod_fqdns <<< "${result}"
    for fqdn in "${pod_fqdns[@]}"; do
      [ "${fqdn%%.*}" = "${extra_fqdn%%.*}" ] && continue 2
    done
    result+="${result:+,}${extra_fqdn}"
  done
  echo "${result}"
}

# ── Sentinel-based switchover ────────────────────────────────────────────────

sentinel_cli_for() {
  local host="${1}"
  local s_port="${SENTINEL_SERVICE_PORT:-26379}"
  # shellcheck disable=SC2206
  _sentinel_cli=(valkey-cli --no-auth-warning ${VALKEY_CLI_TLS_ARGS} -h "${host}" -p "${s_port}")
  if ! is_empty "${SENTINEL_PASSWORD}"; then
    _sentinel_cli+=(-a "${SENTINEL_PASSWORD}")
  fi
}

_do_set_replica_priority() {
  local fqdn="${1}" prio="${2}"
  local output
  build_cli "${fqdn}"
  # Capture only stdout (the Valkey protocol response); redirect stderr to
  # /dev/null so TLS warnings do not pollute the comparison value.
  # valkey-cli exits 0 even for protocol errors, so we check output content.
  if ! output=$(run_with_timeout "${_cli[@]}" CONFIG SET replica-priority "${prio}" 2>/dev/null); then
    echo "WARNING: CONFIG SET replica-priority ${prio} on ${fqdn} failed" >&2
    return 1
  fi
  # Strip \r (valkey-cli may return "OK\r" on some platforms).
  output="${output//$'\r'/}"
  if [ "${output}" = "OK" ]; then
    return 0
  fi
  echo "WARNING: CONFIG SET replica-priority ${prio} on ${fqdn} returned: ${output}" >&2
  return 1
}

set_replica_priority() {
  local fqdn="${1}" prio="${2}"
  call_func_with_retry 3 3 _do_set_replica_priority "${fqdn}" "${prio}"
}

get_replica_priority() {
  local output
  build_cli "$1"
  output=$(run_with_timeout "${_cli[@]}" --raw CONFIG GET replica-priority 2>/dev/null) || return 1
  output="${output//$'\r'/}"
  [[ $output =~ ^replica-priority$'\n'([0-9]+)$ ]] || return 1
  echo "${BASH_REMATCH[1]}"
}

# Only bias pods whose original priorities can be restored. A stale pod list
# after scale-in can include deleted peers. Sentinel must still account for
# every replica it knows about, regardless of which peers responded here.
capture_replica_priorities() {
  local current_fqdn="${3:-${KB_SWITCHOVER_CURRENT_FQDN:-}}"
  local candidate_pod="${2%%.*}" current_pod="${current_fqdn%%.*}"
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

restore_replica_priorities() {
  local i rc=0
  [ "${#_biased_indices[@]}" -gt 0 ] || return 0
  for i in "${_biased_indices[@]}"; do
    if ! set_replica_priority "${_orig_prio_fqdns[i]}" "${_orig_prio_values[i]}"; then
      echo "WARNING: failed to restore replica-priority on ${_orig_prio_fqdns[i]}" >&2
      rc=1
    fi
  done
  return "$rc"
}

parse_sentinel_master_meta() {
  local expected_master_id="${2:-}"
  awk -v expected_master="$expected_master_id" '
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
      if (meta["flags"] != "master" ||
          ("role-reported" in meta && meta["role-reported"] != "master") ||
          meta["num-slaves"] !~ /^[1-9][0-9]*$/ || meta["down-after-milliseconds"] !~ /^[1-9][0-9]*$/) exit 1
      if (expected_master != "") {
        if (!("runid" in meta) || meta["runid"] !~ /^[[:xdigit:]]+$/) exit 1
        if ("id:" meta["runid"] != "id:" expected_master) exit 2
      }
      print meta["num-slaves"], meta["down-after-milliseconds"]
    }
  ' <<< "${1//$'\r'/}"
}

check_sentinel_priority_ready() {
  local sentinel="$1" candidate_id="$2" require_bias="${3:-1}" candidate_fqdn="${4:-}"
  local expected_master_id="${5:-}" ignore_down_priority="${6:-0}"
  local master meta count down_after replicas
  sentinel_cli_for "$sentinel"
  master=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL MASTER "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1
  meta=$(parse_sentinel_master_meta "$master" "$expected_master_id") || return $?
  read -r count down_after <<< "$meta"
  replicas=$(run_with_timeout "${_sentinel_cli[@]}" --raw SENTINEL REPLICAS "$VALKEY_COMPONENT_NAME" 2>/dev/null) || return 1

  # Raw REPLICAS is a flat list of key/value pairs. Only "name" delimits
  # records. Advertised addresses need not resemble the candidate DNS name.
  awk -v candidate="$candidate_id" -v expected="$count" -v down_after="$down_after" -v sentinel="$sentinel" \
      -v require_bias="$require_bias" -v candidate_fqdn="$candidate_fqdn" -v ignore_down_priority="$ignore_down_priority" '
    BEGIN {
      dot = index(candidate_fqdn, ".")
      cand_domain = dot ? substr(candidate_fqdn, dot) : ""
      # Leave 2s below the Sentinel limits (5 x 1000ms for ping, 3 x 10000ms for INFO).
      max_ping_ms = 3000
      max_info_ms = 28000
    }
    function valid_replica(    is_candidate, priority, host, prio_ok) {
      if (!("runid" in field)) return 0
      # Count even ineligible matches, regardless of the order of stale entries.
      is_candidate = ("id:" field["runid"] == "id:" candidate)
      if (is_candidate) {
        found++
        # IP reuse can leave just the stale pod name serving the new runid.
        host = field["name"]
        sub(/:[0-9]+$/, "", host)
        if (cand_domain != "" && length(host) > length(cand_domain) &&
            substr(host, length(host) - length(cand_domain) + 1) == cand_domain &&
            host != candidate_fqdn) {
          ghost_alias = 1
          return 0
        }
      }
      priority = field["slave-priority"]
      if (field["name"] == "" || seen["n:" field["name"]]++ ||
          priority !~ /^[0-9]+$/ || field["flags"] == "" || field["master-link-status"] == "" ||
          field["info-refresh"] !~ /^[0-9]+$/ || field["last-ping-reply"] !~ /^[0-9]+$/ ||
          field["last-ok-ping-reply"] !~ /^[0-9]+$/) return 0

      if (!is_candidate) {
        # After IP reuse several names can point to the same non-candidate.
        if (require_bias && !(ignore_down_priority && ("," field["flags"] ",") ~ /,(s_down|o_down),/) && !(priority == 0 || priority > 1)) return 0
        if (field["runid"] == "") return ("," field["flags"] ",") ~ /,(s_down|o_down),/
        return field["runid"] ~ /^[[:xdigit:]]+$/
      }

      prio_ok = require_bias ? (priority == 1) : (priority + 0 > 0)
      return (prio_ok && field["flags"] == "slave" && field["master-link-status"] == "ok" &&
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
      if (found > 1 || ghost_alias) {
        if (found > 1) {
          printf "WARNING: %s lists candidate runid %s on multiple replicas; stale entries need SENTINEL RESET\n", sentinel, candidate > "/dev/stderr"
        } else {
          printf "WARNING: %s reports ghost_alias for %s (runid %s)\n", sentinel, candidate_fqdn, candidate > "/dev/stderr"
        }
        if (!fatal && !(NR % 2)) exit 3
      }
      if (fatal || bad || NR % 2) exit 1
      if (records != expected) {
        printf "WARNING: %s reports %d replicas but lists %d\n", sentinel, expected, records > "/dev/stderr"
        exit 1
      }
      if (found != 1) exit 1
    }
  ' <<< "${replicas//$'\r'/}" || return $?
}

# A healthy view is necessary, but an alias on any Sentinel vetoes this candidate.
precheck_untargeted_candidate() {
  local cand_fqdn="$1" cand_id="$2" sentinel_fqdns=() sentinel rc healthy=0
  # run_with_timeout should give each read its usual 5s.
  local target_deadline=""
  IFS=',' read -ra sentinel_fqdns <<< "$SENTINEL_POD_FQDN_LIST"
  for sentinel in "${sentinel_fqdns[@]}"; do
    [ -n "$sentinel" ] || continue
    rc=0
    check_sentinel_priority_ready "$sentinel" "$cand_id" 0 "$cand_fqdn" || rc=$?
    case "$rc" in
      2|3) return "$rc" ;;
      0) healthy=$((healthy + 1)) ;;
    esac
  done
  [ "$healthy" -gt 0 ]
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

# Return 0 if accepted, 1 if rejected or never sent, 2 if unknown or in progress.
execute_sentinel_failover() {
  # Check the deadline before dispatch and allow the full 5s for the reply.
  local deadline="${target_deadline:-}" target_deadline=""
  local _sentinel_ver_fqdns=("${_sentinel_ver_fqdns[@]}") _sentinel_ver_modes=("${_sentinel_ver_modes[@]}") _failover_mode=""
  local sentinel_fqdns=() s_fqdn output rc
  local inprog_re='^(\(error\) )?-?INPROG'
  if [ "$#" -gt 0 ]; then
    sentinel_fqdns=("$1")
  else
    IFS=',' read -ra sentinel_fqdns <<< "$SENTINEL_POD_FQDN_LIST"
  fi
  for s_fqdn in "${sentinel_fqdns[@]}"; do
    target_deadline="$deadline"
    sentinel_failover_mode "$s_fqdn" || continue
    sentinel_cli_for "$s_fqdn"
    if [ -n "$deadline" ] && (( SECONDS >= deadline )); then return 1; fi
    target_deadline=""
    rc=0
    if [ "$_failover_mode" = coordinated ]; then
      output=$(run_with_timeout "${_sentinel_cli[@]}" SENTINEL FAILOVER "$VALKEY_COMPONENT_NAME" COORDINATED 2>/dev/null) || rc=$?
    else
      output=$(run_with_timeout "${_sentinel_cli[@]}" SENTINEL FAILOVER "$VALKEY_COMPONENT_NAME" 2>/dev/null) || rc=$?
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
  if [ "$#" -eq 0 ]; then echo "ERROR: all Sentinel FAILOVER attempts failed" >&2; fi
  return 1
}

monotonic_cs() {
  local uptime
  read -r uptime _ < /proc/uptime || return 1
  [[ $uptime =~ ^([0-9]+)\.([0-9]{2})$ ]] || return 1
  echo "$((10#${BASH_REMATCH[1]}${BASH_REMATCH[2]}))"
}

wait_and_execute_targeted_failover() {
  local candidate="$1" candidate_id="$2" fail_fast_on_alias="${3:-0}" live_id priority sentinel sentinel_fqdns=() rc
  local expected_master_id="${4:-}"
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
      (( SECONDS < target_deadline )) || break
      sentinel_failover_mode "$sentinel" || continue
      rc=0
      snapshot_cs=$(monotonic_cs) || {
        echo "ERROR: could not read the monotonic clock" >&2
        return 1
      }
      check_sentinel_priority_ready "$sentinel" "$candidate_id" 1 "$candidate" "$expected_master_id" "$fail_fast_on_alias" || rc=$?
      if [ "$rc" -eq 3 ] && [ "$fail_fast_on_alias" = 1 ]; then
        echo "WARNING: Sentinel alias detected after biasing $candidate; skipping candidate" >&2
        return 3
      fi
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
      execute_sentinel_failover "$sentinel" || rc=$?
      if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; then return 0; fi
    done
    (( SECONDS < target_deadline )) || break
    sleep_when_ut_mode_false 1
  done

  echo "ERROR: no Sentinel confirmed and accepted targeted FAILOVER for $candidate within 30s" >&2
  return 1
}

wait_for_new_master() {
  local expected_fqdn="${1}"   # may be empty (no candidate specified)
  local exclude_fqdn="${2}"    # old primary, which must step down
  local deadline=$((SECONDS + 300))
  # Let run_with_timeout cap the last probe at the remaining verification budget.
  local target_deadline=$deadline remaining fqdn role pod_fqdns=()

  while (( SECONDS < deadline )); do
    IFS=',' read -ra pod_fqdns <<< "$(pod_fqdns_with_candidate "${expected_fqdn}")"
    for fqdn in "${pod_fqdns[@]}"; do
      (( SECONDS < deadline )) || break
      # Match pod names exactly. Probe the old primary only after finding a new one.
      [ "${fqdn%%.*}" != "${exclude_fqdn%%.*}" ] || continue
      if [ -n "$expected_fqdn" ] && [ "${fqdn%%.*}" != "${expected_fqdn%%.*}" ]; then continue; fi
      role=$(get_role "${fqdn}") || continue
      [ "$role" = master ] || continue
      if [ -n "$exclude_fqdn" ] && { ! role=$(get_role "$exclude_fqdn") || [ "$role" != slave ]; }; then
        echo "Waiting for old primary $exclude_fqdn to step down"
        break
      fi
      echo "New primary confirmed: ${fqdn}"
      return 0
    done
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    sleep_when_ut_mode_false "$((remaining < 3 ? remaining : 3))"
  done
  echo "WARNING: could not confirm new primary within 300s" >&2
  return 1
}

# Only untargeted selection may skip a candidate (status 3) before dispatch.
_switchover_targeted() {
  local candidate_fqdn="$1" fail_fast_on_alias="${2:-0}"
  local current_fqdn="${3:-${KB_SWITCHOVER_CURRENT_FQDN:-}}" skipped_pods="${4:-}"
  local expected_run_id="${5:-}"
  local expected_master_id=""
  local unavailable_rc=1 rc=0
  if [ "$fail_fast_on_alias" = 1 ]; then unavailable_rc=3; fi

  # Pre-check: candidate must currently be a slave.
  # If we can determine its role and it is NOT slave, abort immediately —
  # Sentinel cannot promote a non-slave and we would just spin until timeout.
  local candidate_role=""
  local _i
  for _i in 1 2 3; do
    candidate_role=$(get_role "${candidate_fqdn}") || candidate_role=""
    ! is_empty "${candidate_role}" && break
    sleep_when_ut_mode_false 1
  done
  if ! is_empty "${candidate_role}" && [ "${candidate_role}" = "master" ]; then
    # A retry can observe the promotion before the old primary has stepped down.
    if [ -n "$current_fqdn" ] && [ "${current_fqdn%%.*}" != "${candidate_fqdn%%.*}" ]; then
      wait_for_new_master "$candidate_fqdn" "$current_fqdn" || return $?
    fi
    echo "Candidate ${candidate_fqdn} already master — switchover target achieved, returning success (idempotent)." >&2
    return 0
  elif ! is_empty "${candidate_role}" && [ "${candidate_role}" != "slave" ]; then
    echo "ERROR: candidate ${candidate_fqdn} has role='${candidate_role}', expected 'slave' — aborting switchover" >&2
    return "$unavailable_rc"
  elif is_empty "${candidate_role}"; then
    echo "ERROR: could not determine role of ${candidate_fqdn} after retries — aborting targeted switchover" >&2
    return "$unavailable_rc"
  fi

  local candidate_id i fqdn priority
  if ! candidate_id=$(get_run_id "$candidate_fqdn"); then
    echo "ERROR: could not determine candidate run_id on $candidate_fqdn" >&2
    return "$unavailable_rc"
  fi
  if [ -n "$expected_run_id" ] && [ "$candidate_id" != "$expected_run_id" ]; then
    echo "WARNING: candidate $candidate_fqdn run_id changed since precheck ($expected_run_id -> $candidate_id); skipping candidate" >&2
    return "$unavailable_rc"
  fi
  if [ "$fail_fast_on_alias" = 1 ] && [ -n "$current_fqdn" ]; then
    local current_role="" peer_fqdn peer_role peer_pods=()
    if ! current_role=$(get_role "$current_fqdn"); then
      echo "ERROR: could not verify current primary role on $current_fqdn before bias" >&2
      return 1
    fi
    if [ "$current_role" = slave ]; then
      echo "Old primary $current_fqdn already stepped down; verifying without dispatch"
      wait_for_new_master "" "$current_fqdn" || return $?
      return 0
    fi
    if [ "$current_role" != master ]; then
      echo "ERROR: current primary $current_fqdn has unexpected role '$current_role' before bias" >&2
      return 1
    fi
    # A peer may already be promoted while the old primary still reports master.
    IFS=',' read -ra peer_pods <<< "${VALKEY_POD_FQDN_LIST:-}"
    for peer_fqdn in "${peer_pods[@]}"; do
      [ -n "$peer_fqdn" ] && [ "${peer_fqdn%%.*}" != "${current_fqdn%%.*}" ] || continue
      peer_role=$(get_role "$peer_fqdn") || continue
      if [ "$peer_role" = master ]; then
        echo "ERROR: another primary $peer_fqdn detected while $current_fqdn still reports master" >&2
        return 1
      fi
    done
    expected_master_id=$(get_run_id "$current_fqdn" 1) || expected_master_id=""
  fi

  echo "Biasing Sentinel toward candidate ${candidate_fqdn}..."
  local capture_fqdns
  if [ "$fail_fast_on_alias" = 1 ]; then
    capture_fqdns=$(pod_fqdns_with_candidate "$candidate_fqdn" "$current_fqdn")
  else
    capture_fqdns=$(pod_fqdns_with_candidate "$candidate_fqdn")
  fi
  capture_replica_priorities "$capture_fqdns" "$candidate_fqdn" "$current_fqdn" || return 1
  # Priority may have changed since precheck. Check before writing even the old primary.
  if [ "$fail_fast_on_alias" = 1 ]; then
    for i in "${!_orig_prio_fqdns[@]}"; do
      if [ "${_orig_prio_fqdns[i]%%.*}" = "${candidate_fqdn%%.*}" ] && [ "${_orig_prio_values[i]}" = 0 ]; then
        echo "WARNING: skipping $candidate_fqdn with replica-priority=0 (never-promote)" >&2
        return 3
      fi
    done
  fi

  for i in "${!_orig_prio_fqdns[@]}"; do
    fqdn="${_orig_prio_fqdns[i]}"
    # A skipped replica at priority 1 would tie the chosen candidate.
    if [[ ",$skipped_pods," == *",$fqdn,"* ]] && [ "${_orig_prio_values[i]}" != 1 ]; then
      continue
    fi
    if [ "${fqdn%%.*}" = "${candidate_fqdn%%.*}" ]; then
      if [ "${_orig_prio_values[i]}" = 0 ]; then
        echo "WARNING: candidate $fqdn has replica-priority=0 (never-promote); explicit targeted switchover overrides it for this operation." >&2
      fi
      priority=1
    elif [ "${_orig_prio_values[i]}" = 0 ]; then
      # Never make a backup/delayed replica promotable, even temporarily.
      echo "Preserving never-promote replica-priority=0 on $fqdn (bias skipped)."
      continue
    else
      priority=100
    fi

    # A timed-out SET may have been applied before the reply was lost.
    _biased_indices+=("$i")
    if ! set_replica_priority "$fqdn" "$priority"; then
      if [ "$priority" = 1 ]; then
        echo "ERROR: failed to set priority on candidate $fqdn" >&2
      else
        echo "ERROR: failed to normalize priority on $fqdn" >&2
      fi
      restore_replica_priorities || true
      return 1
    fi
  done

  wait_and_execute_targeted_failover "$candidate_fqdn" "$candidate_id" "$fail_fast_on_alias" "$expected_master_id" || rc=$?
  if [ "$rc" -ne 0 ]; then
    restore_replica_priorities || rc=1
    return "$rc"
  fi
  # Defer priority restoration until AFTER wait_for_new_master completes.
  # execute_sentinel_failover returning OK only means Sentinel accepted the
  # command; Sentinel selects the slave asynchronously (~1s window).  Restoring
  # priority=100 before +selected-slave would equalise valkey-1 and valkey-2,
  # letting Sentinel pick by offset/run_id instead of the intended candidate.
  local wfnm_rc=0 verify_target="$candidate_fqdn"
  if [ "$fail_fast_on_alias" = 1 ]; then verify_target=""; fi
  wait_for_new_master "${verify_target}" "${current_fqdn}" || wfnm_rc=$?
  # Restore priorities on both success and failure paths — Sentinel has now
  # committed +switch-master (or timed out), so the bias is no longer needed.
  restore_replica_priorities || true
  return "${wfnm_rc}"
}

switchover_with_sentinel() {
  local candidate_fqdn="$1" current_fqdn="${KB_SWITCHOVER_CURRENT_FQDN:-}"
  if ! is_empty "$candidate_fqdn"; then
    _switchover_targeted "$candidate_fqdn"
    return $?
  fi

  local pods=() fqdn role masters=0
  IFS=',' read -ra pods <<< "${VALKEY_POD_FQDN_LIST:-}"
  if [ -n "$current_fqdn" ]; then
    if role=$(get_role "$current_fqdn") && [ "$role" = slave ]; then
      echo "Old primary $current_fqdn already stepped down; verifying without dispatch"
      if ! wait_for_new_master "" "$current_fqdn"; then
        echo "ERROR: no new primary confirmed after Sentinel failover request" >&2
        return 1
      fi
      return 0
    fi
  else
    for fqdn in "${pods[@]}"; do
      [ -n "$fqdn" ] || continue
      if role=$(get_role "$fqdn") && [ "$role" = master ]; then
        current_fqdn=$fqdn
        masters=$((masters + 1))
      fi
    done
    if [ "$masters" -ne 1 ]; then
      echo "ERROR: expected exactly one current master, found $masters" >&2
      return 1
    fi
  fi

  # The window limits retries only. Always finish the current pass, even
  # after a slow Sentinel or a late alias during targeted failover.
  local precheck_deadline=$((SECONDS + 10)) skipped_pods="" saw_transient priority cand_id rc
  while true; do
    saw_transient=0
    for fqdn in "${pods[@]}"; do
      [ -n "$fqdn" ] && [ "${fqdn%%.*}" != "${current_fqdn%%.*}" ] || continue
      [[ ",$skipped_pods," != *",$fqdn,"* ]] || continue
      role=$(get_role "$fqdn") || continue
      [ "$role" = slave ] || continue
      if ! priority=$(get_replica_priority "$fqdn") || ! [[ $priority =~ ^(0|[1-9][0-9]*)$ ]]; then
        saw_transient=1
        continue
      fi
      if [ "$priority" = 0 ]; then
        echo "WARNING: skipping $fqdn with replica-priority=0 (never-promote)" >&2
        skipped_pods+=",$fqdn"
        continue
      fi
      if ! cand_id=$(get_run_id "$fqdn"); then
        saw_transient=1
        continue
      fi

      rc=0
      precheck_untargeted_candidate "$fqdn" "$cand_id" || rc=$?
      case "$rc" in
        2) wait_for_new_master "" "$current_fqdn"; return $? ;;
        3) echo "WARNING: skipping $fqdn due to a Sentinel alias" >&2 ;;
        0)
          _switchover_targeted "$fqdn" 1 "$current_fqdn" "$skipped_pods" "$cand_id" || rc=$?
          [ "$rc" -eq 3 ] || return "$rc"
          ;;
        *) saw_transient=1; continue ;;
      esac
      skipped_pods+=",$fqdn"
    done
    (( saw_transient && SECONDS < precheck_deadline )) || break
    sleep_when_ut_mode_false 1
  done
  echo "ERROR: no eligible replica for Sentinel failover" >&2
  return 1
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

# ── main ────────────────────────────────────────────────────────────────────
load_common_library

# Only act when KubeBlocks asks us to transfer the primary role
if [ "${KB_SWITCHOVER_ROLE}" != "primary" ]; then
  echo "switchover not for primary role (got '${KB_SWITCHOVER_ROLE}') — exiting."
  exit 0
fi

# ── Sentinel path ──
if ! is_empty "${SENTINEL_COMPONENT_NAME}" && ! is_empty "${SENTINEL_POD_FQDN_LIST}"; then
  echo "Sentinel detected — delegating failover to Sentinel."
  switchover_with_sentinel "${KB_SWITCHOVER_CANDIDATE_FQDN}" || exit 1
  echo "Sentinel switchover complete."
  exit 0
fi

# ── No-Sentinel path ──
echo "ERROR: switchover is unsupported without Sentinel; refusing manual best-effort promotion." >&2
exit 1
