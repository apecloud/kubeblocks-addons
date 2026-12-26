#!/bin/bash
set -eo pipefail

DATA_DIR="${DATA_DIR:-/var/lib/mysql}"
GALERA_SYNCERCTL_BIN="${GALERA_SYNCERCTL_BIN:-/tools/syncerctl}"
GALERA_OVERRIDE_ANNOTATION="${GALERA_OVERRIDE_ANNOTATION:-galera.kubeblocks.io/proceed-without}"
GALERA_WSREP_RECOVER_TIMEOUT_SECONDS="${GALERA_WSREP_RECOVER_TIMEOUT_SECONDS:-600}"
GALERA_WSREP_RECOVER_KILL_AFTER_SECONDS="${GALERA_WSREP_RECOVER_KILL_AFTER_SECONDS:-10}"
GALERA_ELECT_POLL_SECONDS="${GALERA_ELECT_POLL_SECONDS:-3}"
GALERA_ELECT_RELEASE_INTERVAL_SECONDS="${GALERA_ELECT_RELEASE_INTERVAL_SECONDS:-60}"
GALERA_RUNTIME_STATE_DIR="${GALERA_RUNTIME_STATE_DIR:-/tmp}"
NIL_UUID=00000000-0000-0000-0000-000000000000
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# Build wsrep_cluster_address from PEER_FQDNS (comma-separated FQDNs injected by KubeBlocks)
build_cluster_address() {
  local fqdns="${PEER_FQDNS:-}"
  if [ -z "$fqdns" ]; then
    echo "gcomm://"
    return
  fi
  local addr
  addr=$(echo "$fqdns" | tr ',' '\n' | awk '{printf ",%s:4567", $1}' | cut -c2-)
  echo "gcomm://${addr}"
}

# Check whether any peer node has a functioning Galera Primary component.
# Used to distinguish "full cluster restart" (no peers with Primary — pod-0
# should bootstrap) from "single pod restart" (peers with Primary — must
# join, not bootstrap, to avoid split-brain).
#
# A simple TCP probe on port 3306 is insufficient: MariaDB in join mode
# opens port 3306 while stuck in non-Primary/Initialized state. If all
# pods restart simultaneously (podManagementPolicy=Parallel), pod-1/pod-2
# start in join mode with 3306 open, and a TCP-only check would make
# pod-0 also join → all three deadlocked in non-Primary.
#
# Instead, query wsrep_cluster_status on every peer. Only an explicit
# non-Primary answer from every remote peer proves that no Primary is visible.
# A DNS/TCP failure is uncertainty, not evidence that the peer is absent: the
# failed path may be a network partition hiding a still-writable Primary.
_any_peer_alive() {
  local quiet="${1:-}"
  local fqdns="${PEER_FQDNS:-}"
  GALERA_PEER_OBSERVATION="uncertain"
  export GALERA_PEER_OBSERVATION
  if [ -z "$fqdns" ]; then
    [ -z "${quiet}" ] && echo "Peer FQDN list is empty; peer reachability is uncertain, treating as possibly alive to avoid split-brain bootstrap."
    return 0
  fi
  local peer remote_peer_count=0 non_primary_peer_count=0 uncertain_peer_count=0
  for peer in $(echo "$fqdns" | tr ',' ' '); do
    # Boundary self-match: "pod-1" must not match "pod-10". Compare the FQDN
    # host segment (up to the first dot) exactly against POD_NAME.
    case "${peer}" in
      "${POD_NAME}."*|"${POD_NAME}") continue ;;
    esac
    remote_peer_count=$((remote_peer_count + 1))
    if timeout 3 bash -c "echo > /dev/tcp/${peer}/3306" 2>/dev/null; then
      # Port 3306 is open — something is listening. Query wsrep_cluster_status
      # to classify. A refused/dead peer never reaches here (TCP connect
      # fails), so an open port means the peer is up; the only question is
      # whether it is a functioning Primary we must join, or a co-restarting
      # non-Primary node we may ignore.
      #
      # Sentinel discipline (fail closed against split-brain): an EMPTY result
      # is NOT the same as a clean "not Primary" answer. Empty means the query
      # failed (auth error, SST with SQL not yet accepting, load timeout) —
      # the peer could be a live Primary we simply cannot read. Treating that
      # as "no peer" would let this node bootstrap a SECOND Primary. So we
      # retry briefly, and if the status is still unknown while the port stays
      # open, we conservatively treat the peer as alive (block bootstrap).
      local cluster_status="" attempt
      for attempt in 1 2 3; do
        cluster_status=$(MYSQL_PWD="${MARIADB_ROOT_PASSWORD}" timeout 5 mariadb \
          -u"${MARIADB_ROOT_USER}" -h "${peer}" -P3306 --ssl=0 -N -s \
          -e "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null \
          | awk '{print $2}')
        [ -n "${cluster_status}" ] && break
        sleep 1
      done
      if [ "${cluster_status}" = "Primary" ]; then
        GALERA_PEER_OBSERVATION="primary"
        export GALERA_PEER_OBSERVATION
        echo "Peer ${peer} is alive with wsrep_cluster_status=Primary."
        return 0
      fi
      if [ -z "${cluster_status}" ]; then
        # Port open but status unreadable after retries → a possibly-live
        # Primary. Keep scanning because another peer may explicitly report a
        # Primary component; if none does, the aggregate stays uncertain and
        # automatic bootstrap remains blocked.
        [ -z "${quiet}" ] && echo "Peer ${peer} port 3306 open but wsrep_cluster_status unreadable after retries; treating as possibly-alive to avoid split-brain bootstrap."
        uncertain_peer_count=$((uncertain_peer_count + 1))
        continue
      fi
      # Non-empty, non-Primary (e.g. non-Primary / Disconnected): a definitive
      # answer that the peer is not in a functioning cluster — safe to skip.
      non_primary_peer_count=$((non_primary_peer_count + 1))
      [ -z "${quiet}" ] && echo "Peer ${peer} port 3306 open but wsrep_cluster_status=${cluster_status} (not Primary, skipping)."
    else
      [ -z "${quiet}" ] && echo "Peer ${peer} TCP reachability is uncertain; treating as possibly alive to avoid split-brain bootstrap."
      uncertain_peer_count=$((uncertain_peer_count + 1))
    fi
  done
  if [ "${remote_peer_count}" -gt 0 ] \
    && [ "${non_primary_peer_count}" -eq "${remote_peer_count}" ]; then
    GALERA_PEER_OBSERVATION="non-primary"
    export GALERA_PEER_OBSERVATION
    return 1
  fi
  if [ "${uncertain_peer_count}" -gt 0 ]; then
    GALERA_PEER_OBSERVATION="uncertain"
    export GALERA_PEER_OBSERVATION
    [ -z "${quiet}" ] && echo "No explicit Primary was observed and at least one remote peer is uncertain; refusing automatic bootstrap."
    return 0
  fi
  [ -z "${quiet}" ] && echo "No remote peer could be classified; peer reachability is uncertain, treating as possibly alive to avoid split-brain bootstrap."
  return 0
}

# Wait until at least one peer has a Primary component before starting
# MariaDB in join mode. Prevents non-pod-0 nodes from forming a dead
# non-Primary group during full cluster restart:
#
# Without this wait, pod-1/pod-2 start MariaDB in join mode, connect to
# each other via Galera group communication, and form a 2-node non-Primary
# partition (seqno=-1, can't elect primary). Meanwhile pod-0 bootstraps
# independently. The two partitions are separate Galera clusters — pod-1/2
# will never discover pod-0's new primary because they're already locked
# in their own dead group communication session.
#
# With this wait, pod-1/pod-2 delay starting MariaDB until pod-0 has
# bootstrapped and is reporting wsrep_cluster_status=Primary. They then
# join pod-0's cluster cleanly.
_wait_for_primary_peer() {
  if _any_peer_alive \
    && [ "${GALERA_PEER_OBSERVATION:-uncertain}" = "primary" ]; then
    return 0
  fi
  echo "No peer has Primary component. Waiting for bootstrap node..."
  local max_wait="${GALERA_PRIMARY_PEER_WAIT_SECONDS:-120}"
  local elapsed=0
  while [ "${elapsed}" -lt "${max_wait}" ]; do
    sleep 3
    elapsed=$((elapsed + 3))
    if _any_peer_alive quiet \
      && [ "${GALERA_PEER_OBSERVATION:-uncertain}" = "primary" ]; then
      echo "Found peer with Primary component after ${elapsed}s."
      return 0
    fi
  done
  echo "No Primary peer found after ${max_wait}s. Deferring join to avoid forming a separate non-Primary Galera partition."
  return 1
}

# Run wsrep-recover to extract the last committed position from InnoDB.
# This is local evidence only. It is not enough to decide the cluster-wide
# latest node after a full crash, because this pod cannot read peer PVCs.
_wsrep_recover_seqno() {
  local recover_output
  recover_output=$(mariadbd --wsrep-recover 2>&1) || true
  local recovered_seqno
  # `|| true`: a no-match grep returns 1 and, under set -eo pipefail, would
  # abort the script if this function is ever called outside an if/&&/||
  # context. The crash-recovery path is exactly where "Recovered position" may
  # be absent (empty/corrupt datadir), so keep it robust regardless of caller.
  recovered_seqno=$(echo "$recover_output" | grep 'Recovered position' | sed 's/.*://' | tail -1 || true)
  echo "wsrep-recover: seqno=${recovered_seqno:-unknown}"
}

_grastate_seqno() {
  awk -F: '/^seqno:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }' "${DATA_DIR}/grastate.dat"
}

_mariadbd_pids() {
  pidof mariadbd 2>/dev/null || pgrep -x mariadbd 2>/dev/null || true
}

# Capture the previous container generation's preStop marker by atomically
# promoting it to a retry-pending marker. The marker alone is not bootstrap
# authority: preStop creates it before
# attempting SQL shutdown, so a failed/aborted shutdown can leave it behind.
# Combined with Galera's exact safe_to_bootstrap=1 election, however, it proves
# that this PVC completed the addon's graceful-shutdown path.  That lets the
# elected last node bootstrap an orderly full-cluster restart even while every
# stopped peer is (correctly) classified as unreachable/uncertain.  A crashed
# or partitioned running node has safe_to_bootstrap=0 and therefore cannot use
# this marker to bypass the fail-closed peer check. The distinct pending name
# separates prior-generation election evidence from the current generation's
# .galera-shutting-down self-heal guard. Keep the pending file until the watcher
# positively observes this process Synced in a Primary component; an entrypoint
# or MariaDB failure before then must leave the same evidence for the retry.
_capture_prior_graceful_shutdown_evidence() {
  GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
  local shutdown_marker="${DATA_DIR}/.galera-shutting-down"
  local pending_marker="${DATA_DIR}/.galera-bootstrap-pending"

  if [ -e "${pending_marker}" ] || [ -L "${pending_marker}" ]; then
    # A previous launch attempt reached exec but never established Primary.
    # Keep that authority. If its own preStop also left the ordinary shutdown
    # guard, collapse the duplicate so the new generation starts with a clean
    # current-generation guard while the retry authority remains durable.
    if [ -e "${shutdown_marker}" ] || [ -L "${shutdown_marker}" ]; then
      if ! rm -f "${shutdown_marker}"; then
        echo "Galera startup failed: could not collapse duplicate graceful-shutdown marker ${shutdown_marker}" >&2
        return 1
      fi
      if [ -e "${shutdown_marker}" ] || [ -L "${shutdown_marker}" ]; then
        echo "Galera startup failed: duplicate graceful-shutdown marker still exists after collapse: ${shutdown_marker}" >&2
        return 1
      fi
    fi
    GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
  elif [ -e "${shutdown_marker}" ] || [ -L "${shutdown_marker}" ]; then
    if ! mv "${shutdown_marker}" "${pending_marker}"; then
      echo "Galera startup failed: could not promote graceful-shutdown marker to retry-pending authority: ${shutdown_marker}" >&2
      return 1
    fi
    if [ ! -e "${pending_marker}" ] && [ ! -L "${pending_marker}" ]; then
      echo "Galera startup failed: retry-pending bootstrap authority missing after promotion: ${pending_marker}" >&2
      return 1
    fi
    GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
  fi
  export GALERA_PRIOR_GRACEFUL_SHUTDOWN
}

# Complete captured graceful-shutdown evidence only after the watcher has
# positively observed this mariadbd Synced in a Primary component. Until that
# post-launch business-state gate closes, every failure path preserves the
# retry-pending marker. A cleanup failure is reported and retried on the next
# watcher tick instead of claiming the generation is complete.
_complete_prior_graceful_shutdown_evidence() {
  if [ "${GALERA_PRIOR_GRACEFUL_SHUTDOWN:-0}" != "1" ]; then
    GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
    export GALERA_PRIOR_GRACEFUL_SHUTDOWN
    return 0
  fi

  local marker="${DATA_DIR}/.galera-bootstrap-pending"
  if [ ! -e "${marker}" ] && [ ! -L "${marker}" ]; then
    echo "Galera startup failed: retry-pending bootstrap authority disappeared before Primary convergence: ${marker}" >&2
    return 1
  fi
  if ! rm -f "${marker}"; then
    echo "Galera startup failed: could not complete retry-pending bootstrap authority ${marker}" >&2
    return 1
  fi
  if [ -e "${marker}" ] || [ -L "${marker}" ]; then
    echo "Galera startup failed: retry-pending bootstrap authority still exists after completion: ${marker}" >&2
    return 1
  fi
  GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
  export GALERA_PRIOR_GRACEFUL_SHUTDOWN
}

# Watcher start-up initialization: clear stale role/liveness markers left on the
# PV by a previous container generation. Both shutdown/election markers are
# deliberately excluded: capture owns promotion to retry-pending authority and
# the Primary watcher owns completion. A stale .galera-role/.galera-synced
# would let the probe publish a role
# before the watcher has re-observed Galera state. Extracted as a helper (not
# inline in the watcher subshell) so the reset is directly callable and
# unit-testable, and so any future start-up call site stays covered.
_clear_stale_markers_on_start() {
  rm -f "${DATA_DIR}/.galera-synced" \
        "${DATA_DIR}/.galera-role"
}

# The entrypoint and gosu exec in place. Do not interrupt first-time setup
# or signal the temporary server it starts under a different PID.
_forward_stop() {
  local pid="$1" comm proc_root="${GALERA_PROC_ROOT:-/proc}"
  while kill -0 "${pid}" 2>/dev/null; do
    if read -r comm 2>/dev/null < "${proc_root}/${pid}/comm" && [ "${comm}" = mariadbd ]; then
      kill -TERM "${pid}" 2>/dev/null || true
      return 0
    fi
    sleep 1
  done
}

_run_mariadbd() {
  # Stay PID 1 so the watcher can SIGKILL a stuck joiner. The stop flag
  # belongs to this container only and must never become bootstrap evidence.
  local pid rc=0 stopping=0 stop_flag="${GALERA_STOP_FLAG:-/run/.galera-stop-requested}"
  rm -f "${stop_flag}" 2>/dev/null || true
  docker-entrypoint.sh mariadbd "$@" &
  pid=$!
  trap '
    if [ "${stopping}" = 0 ]; then
      stopping=1
      : > "${stop_flag}" || true
      _forward_stop "${pid}" &
    fi
  ' TERM INT

  # A trapped signal interrupts wait. Retrieve the actual child's status
  # even if it exited during the trap. Never wait for the watcher or SST.
  while kill -0 "${pid}" 2>/dev/null; do
    wait "${pid}" || true
  done
  wait "${pid}" || rc=$?
  if [ -n "${GALERA_WATCHER_PID:-}" ]; then
    kill -TERM "$GALERA_WATCHER_PID" 2>/dev/null || true
  fi
  exit "${rc}"
}

_innodb_state() {
  local pid="$1" fds line state=unknown
  if ! fds=$(gosu mysql ls -l "${GALERA_PROC_ROOT:-/proc}/${pid}/fd" 2>/dev/null); then
    echo unknown
    return 0
  fi
  # A successful but empty listing (e.g. "total 0") proves nothing.
  while IFS= read -r line; do
    [[ "${line}" == *" -> "* ]] || continue
    case "${line}" in
      */ibdata1|*/ib_logfile0) echo opened; return 0 ;;
    esac
    state=closed
  done <<< "${fds}"
  echo "${state}"
}

_shutdown_requested() {
  [ -f "${DATA_DIR}/.galera-shutting-down" ] || [ -f "${GALERA_STOP_FLAG:-/run/.galera-stop-requested}" ]
}

_restart_mariadbd_for_self_heal() {
  local reason="$1" mode="${2:-non-primary}" pids pid
  local sock="${SOCK:-/run/mysqld/mysqld.sock}"
  # preStop writes .galera-shutting-down before checking the view (up to 15s wait).
  # PID 1 marks /run on TERM.
  if _shutdown_requested; then
    echo "SELF-HEALING: skipped (${reason}): graceful shutdown in progress."
    return 0
  fi
  pids=$(_mariadbd_pids)
  if [ -z "${pids}" ]; then
    echo "SELF-HEALING: ${reason}. No mariadbd process found."
    return 0
  fi

  if [ "${mode}" = socketless ]; then
    # TERM is blocked before the socket opens. A pending TERM would shut
    # down a recovering server later. Only kill a confirmed stalled joiner.
    local pass state
    for pass in 1 2; do
      for pid in ${pids}; do
        state=$(_innodb_state "${pid}")
        case "${state}" in
          closed) ;;
          opened)
            echo "SELF-HEALING: InnoDB files opened by pid ${pid}. Skipping restart."
            return 0 ;;
          *)
            echo "SELF-HEALING: WARNING: unknown InnoDB state for pid ${pid}. Skipping restart."
            return 0 ;;
        esac
      done
      # Recovery can begin during the SST process check. Inspect the same
      # PIDs again, then use only builtins until KILL to minimize the race.
      [ -f "${DATA_DIR}/sst_in_progress" ] && return 0
      if [ "${pass}" = 1 ] && pgrep -f 'wsrep_sst_' >/dev/null 2>&1; then
        return 0
      fi
      [ -S "${sock}" ] && return 0
      _shutdown_requested && return 0
    done
    echo "SELF-HEALING: ${reason}. InnoDB files closed. Sending SIGKILL to pid(s): ${pids}."
  else
    local grace="${GALERA_SELF_HEAL_TERM_GRACE_SECONDS:-60}" elapsed live
    echo "SELF-HEALING: ${reason}. Sending SIGTERM to mariadbd pid(s): ${pids}."
    kill -TERM ${pids} 2>/dev/null || echo "SELF-HEALING: SIGTERM failed for mariadbd pid(s): ${pids}."
    for ((elapsed=0; elapsed<grace; elapsed++)); do
      sleep 1
      live=""
      for pid in ${pids}; do
        if kill -0 "${pid}" 2>/dev/null; then live="${live:+${live} }${pid}"; fi
      done
      [ -n "${live}" ] || return 0
      pids="${live}"
    done
    _shutdown_requested && return 0
    echo "SELF-HEALING: mariadbd still running after SIGTERM. Sending SIGKILL to pid(s): ${pids}."
  fi
  kill -KILL ${pids} 2>/dev/null || echo "SELF-HEALING: SIGKILL failed for mariadbd pid(s): ${pids}."
}

# Determine whether this node should bootstrap.
#
# ONLY an already safe bootstrap state may bootstrap automatically. Galera may
# mark any pod safe after a clean full shutdown, not necessarily pod-0. Full
# crash recovery with safe_to_bootstrap=0 is intentionally fail-closed: this pod
# only knows its own recovered seqno and cannot prove that it is the latest node.
#
# Bootstrap if ALL of: no peer is already running, AND one of:
#   (a) Fresh cluster: no initialized data directory yet.
#   (b) Restart after clean shutdown: local grastate.dat has safe_to_bootstrap=1.
# Refuse automatic bootstrap for:
#   (c) Full cluster crash recovery: pod-0 grastate.dat has safe_to_bootstrap=0.
#       Runs wsrep-recover for local evidence, then defers instead of guessing
#       pod-0 is the latest node.
should_bootstrap() {
  local pod_index="${POD_NAME##*-}"

  if [ -f "${DATA_DIR}/grastate.dat" ]; then
    # If any peer is already running, join instead of bootstrapping.
    # This handles single-pod restart and rolling restart correctly.
    if _any_peer_alive; then
      if [ "${GALERA_PEER_OBSERVATION:-primary}" = "uncertain" ] \
        && grep -qE "^safe_to_bootstrap:[[:space:]]+1[[:space:]]*$" "${DATA_DIR}/grastate.dat"; then
        if [ "${GALERA_PRIOR_GRACEFUL_SHUTDOWN:-0}" = "1" ]; then
          # Galera elected this exact PVC as the last clean node, and the addon
          # preStop marker binds that election to the immediately preceding
          # graceful-shutdown lifecycle.  This is stronger evidence than the
          # ambiguous TCP failure and is the only uncertainty override.
          unset GALERA_BOOTSTRAP_DEFER_REASON
          echo "grastate.dat: safe_to_bootstrap=1 and prior graceful-shutdown marker present; ${POD_NAME} will bootstrap despite unreachable stopped peers."
        else
          GALERA_BOOTSTRAP_DEFER_REASON="peer reachability uncertain; refuse automatic bootstrap"
          export GALERA_BOOTSTRAP_DEFER_REASON
          echo "Peer state is uncertain. Refusing automatic Galera bootstrap until every remote peer is explicitly non-Primary."
          return 1
        fi
      else
        echo "Peers alive. ${POD_NAME} will join existing cluster."
        return 1
      fi
    fi

    # No peers alive: this is a full cluster restart. seqno=-1 has TWO
    # indistinguishable-by-seqno causes that must NOT be handled the same:
    #   (1) Fresh Galera PVC: grastate.dat has seqno=-1 AND
    #       safe_to_bootstrap=1 (Galera writes stb=1 on first datadir init).
    #   (2) Hard crash (OOM-kill / node power loss / SIGKILL): a *running*
    #       node's grastate.dat also carries seqno=-1, but with
    #       safe_to_bootstrap=0 — the clean-shutdown election never ran.
    #       This is exactly the full-cluster crash the header contract (c)
    #       forbids auto-bootstrapping: pod-0 doing so would start a
    #       possibly-stale Primary and SST away committed data on 1/2.
    # So the seqno=-1 fast-path must ALSO require safe_to_bootstrap=1. A
    # seqno=-1 + stb=0 pod falls through to the fail-closed crash-recovery
    # branch below and defers instead of guessing it is the latest node.
    local grastate_seqno
    grastate_seqno=$(_grastate_seqno)
    if [ "${grastate_seqno}" = "-1" ] \
      && grep -qE "^safe_to_bootstrap:[[:space:]]+1[[:space:]]*$" "${DATA_DIR}/grastate.dat"; then
      if [ "$pod_index" = "0" ]; then
        echo "Fresh grastate.dat seqno=-1 safe_to_bootstrap=1, pod-0 will bootstrap."
        return 0
      fi
      echo "Fresh grastate.dat seqno=-1 safe_to_bootstrap=1, ${POD_NAME} will wait for pod-0 bootstrap."
      return 1
    fi

    if grep -qE "^safe_to_bootstrap:[[:space:]]+1[[:space:]]*$" "${DATA_DIR}/grastate.dat"; then
      echo "grastate.dat: safe_to_bootstrap=1, ${POD_NAME} will bootstrap."
    else
      if [ "$pod_index" = "0" ]; then
        echo "No peers alive and local grastate.dat is not safe_to_bootstrap."
        _wsrep_recover_seqno
        GALERA_BOOTSTRAP_DEFER_REASON="latest seqno unknown; refuse pod-0-only crash recovery bootstrap"
        export GALERA_BOOTSTRAP_DEFER_REASON
        echo "Refusing automatic Galera crash recovery bootstrap: latest node cannot be proven from this pod. Manual latest-seqno election is required."
      fi
      return 1
    fi
    return 0
  fi

  # (a) Fresh cluster: no data directory, must be pod-0
  if [ "$pod_index" = "0" ] && [ ! -d "${DATA_DIR}/mysql" ]; then
    echo "Fresh cluster, pod-0 will bootstrap."
    return 0
  fi

  return 1
}

_path_exists() {
  [ -e "$1" ] || [ -L "$1" ]
}

# Keep PID 1 in an interruptible wait, including during long InnoDB recovery.
_startup_run() {
  local rc=0
  "$@" &
  startup_pid=$!
  wait "$startup_pid" || rc=$?
  startup_pid=""
  return "$rc"
}

_interrupt_startup() {
  trap '' TERM INT
  if [ -n "$startup_pid" ]; then
    kill -TERM "$startup_pid" 2>/dev/null || true
    # GNU timeout owns a process group. Bound shutdown even if InnoDB
    # is still blocking TERM while recovering.
    sleep 0.1 || true
    kill -KILL -- "-$startup_pid" 2>/dev/null || true
    kill -KILL "$startup_pid" 2>/dev/null || true
    wait "$startup_pid" 2>/dev/null || true
  fi
  [ -z "$recover_log" ] || rm -f "$recover_log" || true
  exit "$1"
}

_write_atomic() {
  local tmp
  [ ! -d "$1" ] || return 1
  tmp=$(mktemp "$1.tmp.XXXXXX") || return 1
  if ! printf '%s\n' "$2" > "$tmp" || ! mv -f "$tmp" "$1"; then
    rm -f "$tmp"
    return 1
  fi
}

_rewrite_grastate_fields() {
  local file="$DATA_DIR/grastate.dat" tmp="$DATA_DIR/.grastate.dat.tmp.$$"
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  rm -f "$tmp" || return 1
  if ! awk -v seq="$1" -v safe="$2" '
    /^seqno:/ && seq != "keep" { print "seqno: " seq; has_seq=1; next }
    /^safe_to_bootstrap:/ { print "safe_to_bootstrap: " safe; has_safe=1; next }
    { print }
    END {
      if (!has_seq && seq != "keep") print "seqno: " seq
      if (!has_safe) print "safe_to_bootstrap: " safe
    }
  ' "$file" > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chown mysql:mysql "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
  [ -f "$file" ] && [ ! -L "$file" ] &&
    grep -qx "safe_to_bootstrap: $2" "$file" &&
    { [ "$1" = keep ] || [ "$(_grastate_seqno)" = "$1" ]; }
}

_grastate_uuid() {
  local file="$DATA_DIR/grastate.dat"
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  awk '/^uuid:/ { sub(/^uuid:[ \t]*/, ""); sub(/[ \t]+$/, ""); print; exit }' "$file" |
    tr '[:upper:]' '[:lower:]'
}

# A failed probe is reported as such and retried. A valid checkpoint on an
# untrusted disk still supplies a high-water mark that can block a stale winner.
_probe_local_recovery_state() {
  local file="$DATA_DIR/grastate.dat" disk_uuid="" uuid seqno
  local position_re='^([^:]+):(-?[0-9]+)(,[0-9]+-[0-9]+-[0-9]+)?$'
  recovery_group="" recovery_pos=-1 rec_raw_pos=""
  if _path_exists "$DATA_DIR/sst_in_progress"; then
    recovery_state=ineligible
    return 0
  fi
  if _path_exists "$file"; then
    disk_uuid=$(_grastate_uuid) && [[ $disk_uuid =~ $UUID_RE ]] || return 1
  elif ! _path_exists "$DATA_DIR/mysql" && ! _path_exists "$DATA_DIR/ibdata1"; then
    recovery_state=empty
    return 0
  fi

  recover_log=$(mktemp "$GALERA_RUNTIME_STATE_DIR/.galera-recover.XXXXXX") || return 1
  if ! _startup_run timeout --kill-after="$GALERA_WSREP_RECOVER_KILL_AFTER_SECONDS" \
      "$GALERA_WSREP_RECOVER_TIMEOUT_SECONDS" mariadbd \
      --user=mysql --datadir="$DATA_DIR" --wsrep-cluster-address="$1" \
      --skip-networking --disable-log-error --wsrep-recover > "$recover_log" 2>&1; then
    rm -f "$recover_log"
    return 1
  fi
  rec_raw_pos=$(awk '/WSREP: Recovered position:/ {
      sub(/^.*WSREP: Recovered position:[ \t]*/, ""); pos=$1
    } END {print pos}' "$recover_log") || rec_raw_pos=""
  rm -f "$recover_log"
  [[ $rec_raw_pos =~ $position_re ]] || return 1
  uuid="${BASH_REMATCH[1]}" seqno="${BASH_REMATCH[2]}"
  uuid=$(printf '%s' "$uuid" | tr '[:upper:]' '[:lower:]')
  [[ $uuid =~ $UUID_RE ]] || return 1

  recovery_state=ineligible
  if [ -n "$disk_uuid" ] && [ "$disk_uuid" != "$NIL_UUID" ]; then
    recovery_group="$disk_uuid"
    [ "$uuid" != "$NIL_UUID" ] || return 0
    [ "$uuid" = "$disk_uuid" ] || return 1
    if [ "$seqno" -ge 0 ]; then
      recovery_state=candidate
      recovery_pos="$seqno"
    fi
  elif [ "$seqno" -ge 0 ]; then
    recovery_pos="$seqno"
    if [ "$uuid" != "$NIL_UUID" ]; then recovery_group="$uuid"; fi
  fi
}

_can_claim() {
  local seq_re='^[0-9]+$'
  [ "${GALERA_PRIOR_GRACEFUL_SHUTDOWN:-0}" = 1 ] &&
    ! _path_exists "$reported" && ! _path_exists "$DATA_DIR/sst_in_progress" &&
    grastate_uuid=$(_grastate_uuid) && [[ $grastate_uuid =~ $UUID_RE ]] &&
    [ "$grastate_uuid" != "$NIL_UUID" ] &&
    grastate_seqno=$(_grastate_seqno) && [[ $grastate_seqno =~ $seq_re ]] &&
    grep -qE '^safe_to_bootstrap:[[:space:]]+1[[:space:]]*$' "$DATA_DIR/grastate.dat"
}

_revoke_graceful_shutdown() {
  local file="$DATA_DIR/grastate.dat"
  # A failed disk cleanup must retry cleanup, never a rejected claim.
  GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
  if [ -f "$file" ] && [ ! -L "$file" ] && grep -qE '^safe_to_bootstrap:[[:space:]]+1[[:space:]]*$' "$file"; then
    _rewrite_grastate_fields keep 0 || return 1
  fi
  rm -f "$DATA_DIR/.galera-bootstrap-pending" "$DATA_DIR/.galera-shutting-down"
}

_record_enrollment() {
  _write_atomic "$enrolled" "$POD_UID" && rm -f "$reported" && ! _path_exists "$reported"
}

_ensure_withdrawn_and_enrolled() {
  local uid=""
  if ! _path_exists "$reported" && [ -f "$enrolled" ] && [ ! -L "$enrolled" ] &&
      IFS= read -r uid < "$enrolled" && [ "$uid" = "$POD_UID" ]; then
    return 0
  fi
  _startup_run "$GALERA_SYNCERCTL_BIN" elect release || return 1
  _record_enrollment
}

_prepare_join() {
  _revoke_graceful_shutdown && _ensure_withdrawn_and_enrolled || return 1
  if [ "$recovery_state" = candidate ]; then
    _rewrite_grastate_fields -1 0 || return 1
    wsrep_args+=("--wsrep-start-position=$rec_raw_pos")
  fi
  echo "Joining Galera Primary at $cluster_address."
}

_primary_visible() {
  _any_peer_alive quiet && [ "$GALERA_PEER_OBSERVATION" = primary ]
}

_election_step() {
  local rc=0 grastate_uuid grastate_seqno claimed=0
  local report=()
  if [ ! -f "$GALERA_SYNCERCTL_BIN" ] || [ ! -x "$GALERA_SYNCERCTL_BIN" ] || [ -z "${POD_UID:-}" ]; then
    echo "Galera recovery requires executable syncerctl and POD_UID." >&2
    return 1
  fi
  if _startup_run _primary_visible; then
    _prepare_join
    return
  fi

  if _can_claim; then
    _startup_run "$GALERA_SYNCERCTL_BIN" elect --claim --group "$grastate_uuid" \
      --position "$grastate_seqno" || rc=$?
    case "$rc" in
      0) claimed=1 ;;
      10) _revoke_graceful_shutdown || return 1 ;;
      *) echo "Galera claim failed (exit $rc)." >&2; return 1 ;;
    esac
  elif _path_exists "$DATA_DIR/.galera-bootstrap-pending"; then
    _revoke_graceful_shutdown || return 1
  fi

  if [ "$claimed" = 0 ]; then
    if [ -z "$recovery_state" ] || [ "$recovery_state" = probe-failed ]; then
      _probe_local_recovery_state "$cluster_address" || recovery_state=probe-failed
    fi
    case "$recovery_state" in
      empty) report=(--empty) ;;
      candidate) report=(--group "$recovery_group" --position "$recovery_pos") ;;
      ineligible)
        report=(--eligible=false)
        if [ -n "$recovery_group" ]; then report+=(--group "$recovery_group"); fi
        report+=(--position "$recovery_pos") ;;
      probe-failed) report=(--probe-failed) ;;
    esac
    # A crash after submitting a report must force withdrawal on the next join.
    _write_atomic "$reported" "$POD_UID" || return 1
    rc=0
    _startup_run "$GALERA_SYNCERCTL_BIN" elect "${report[@]}" \
      --override-annotation "$GALERA_OVERRIDE_ANNOTATION" || rc=$?
    case "$recovery_state:$rc" in
      *:10) return 10 ;;
      candidate:0|candidate:11|empty:12) ;;
      *) echo "Galera election failed ($recovery_state, exit $rc)." >&2; return 1 ;;
    esac
  fi

  # Recheck before changing grastate or consuming the local report.
  if _startup_run _primary_visible; then
    _prepare_join
    return
  fi
  _record_enrollment || return 1
  if [ "$recovery_state" = candidate ]; then
    _rewrite_grastate_fields -1 1 || return 1
  fi
  wsrep_args+=(--wsrep-new-cluster)
  # Forced recovery must generate a new UUID to fence the missing members.
  if [ "$recovery_state" = candidate ] && [ "$rc" = 0 ]; then
    wsrep_args+=("--wsrep-start-position=$rec_raw_pos")
  fi
  echo "Starting Galera bootstrap (${recovery_state:-claim}, exit $rc)."
}

_wait_for_election() {
  local startup_pid="" recover_log="" rc
  local reported="$DATA_DIR/.galera-recovery-reported" enrolled="$DATA_DIR/.galera-recovery-enrolled"
  local recovery_state="" recovery_group="" recovery_pos=-1 rec_raw_pos=""
  trap '_interrupt_startup 143' TERM
  trap '_interrupt_startup 130' INT
  until _clear_stale_markers_on_start && _prepare_data_dir; do
    echo "Galera data directory preparation failed, retrying before election." >&2
    _startup_run sleep "$GALERA_ELECT_POLL_SECONDS" || return 1
  done
  while true; do
    rc=0
    _election_step || rc=$?
    if [ "$rc" = 0 ]; then break; fi
    if [ "$rc" != 10 ]; then echo "Galera recovery blocked, retrying before startup." >&2; fi
    _startup_run sleep "$GALERA_ELECT_POLL_SECONDS" || return 1
  done
  trap - TERM INT
}

setup_data_dir() {
  mkdir -p "${DATA_DIR}"/{log,binlog,tmp} || return 1
  chown -R mysql:mysql "${DATA_DIR}" || true
}

_report_previous_prestop_outcome() {
  local f="${DATA_DIR}/.galera-prestop-outcome" line="" LC_ALL=C
  { [ -f "$f" ] && [ ! -L "$f" ]; } || return 0
  # Bash strips NUL in command substitutions. Map it to a byte the ASCII check rejects.
  line=$(head -c 512 -- "$f" 2>/dev/null | head -n 1 | LC_ALL=C tr '\000' '\001') || line=""
  if [[ $line == "galera-prestop at="* && $line != *[^\ -~]* ]]; then
    echo "Galera previous preStop: ${line}" || true
  else
    echo "Galera previous preStop: ignored (unexpected content)" || true
  fi
  return 0
}

remove_stale_galera_sst_auth() {
  local stale_sst_auth="${DATA_DIR}/.galera-sst-auth.cnf"

  # A broken symlink is still a credential-path residue, so test both normal
  # existence and symlink existence before deciding there is nothing to scrub.
  if [ ! -e "${stale_sst_auth}" ] && [ ! -L "${stale_sst_auth}" ]; then
    return 0
  fi
  if ! rm -f "${DATA_DIR}/.galera-sst-auth.cnf" 2>/dev/null; then
    echo "Galera startup failed: failed to delete stale SST credential ${stale_sst_auth}" >&2
    return 1
  fi
  if [ -e "${stale_sst_auth}" ] || [ -L "${stale_sst_auth}" ]; then
    echo "Galera startup failed: stale SST credential ${stale_sst_auth} still exists after deletion" >&2
    return 1
  fi
}

_read_wsrep_status() {
  local rows key value
  STATE="" CLUSTER_STATUS="" WSREP_UUID="" WSREP_INCOMING=""
  rows=$(MYSQL_PWD="$MARIADB_ROOT_PASSWORD" timeout 5 mariadb -u"$MARIADB_ROOT_USER" \
    -S "$SOCK" -N -s -e "SHOW STATUS WHERE Variable_name IN ('wsrep_local_state','wsrep_cluster_status','wsrep_cluster_state_uuid','wsrep_incoming_addresses')" \
    2>/dev/null) || return 1
  while read -r key value; do
    case "$key" in
      wsrep_local_state) STATE="$value" ;;
      wsrep_cluster_status) CLUSTER_STATUS="$value" ;;
      wsrep_cluster_state_uuid) WSREP_UUID="$value" ;;
      wsrep_incoming_addresses) WSREP_INCOMING="$value" ;;
    esac
  done <<< "$rows"
}

_release_healthy() {
  local tok token_re='^[A-Za-z0-9_-]+$'
  # The heartbeat that triggered this task predates the coordination snapshot.
  # Only a fresh SQL observation can release this round's claim.
  tok=$("$GALERA_SYNCERCTL_BIN" elect release --print-token) || return 1
  [[ $tok =~ $token_re ]] || return 1
  _read_wsrep_status || return 1
  [ "$STATE" = 4 ] && [ "$CLUSTER_STATUS" = Primary ] &&
    [ -n "$WSREP_UUID" ] && [ "$WSREP_UUID" != "$NIL_UUID" ] && [ -n "$WSREP_INCOMING" ] || return 1
  "$GALERA_SYNCERCTL_BIN" elect release --token "$tok" --group "$WSREP_UUID" \
    --member-ips "$WSREP_INCOMING" || return 1
  _write_atomic "$ELECT_RELEASE_FILE" "$(date +%s)|$WSREP_UUID|$WSREP_INCOMING"
}

_elect_release_tick() {
  local now last_ts="" last_uuid="" last_addrs=""
  if [ -n "$ELECT_RELEASE_BG_PID" ]; then
    if kill -0 "$ELECT_RELEASE_BG_PID" 2>/dev/null; then return 0; fi
    if wait "$ELECT_RELEASE_BG_PID"; then
      ELECT_RELEASE_LAST_FAIL_TS=0
    else
      ELECT_RELEASE_LAST_FAIL_TS=$(date +%s)
      echo "Galera health release failed, will retry." >&2
    fi
    ELECT_RELEASE_BG_PID=""
  fi
  [ "$STATE" = 4 ] && [ "$CLUSTER_STATUS" = Primary ] || return 0
  now=$(date +%s)
  (( now - ELECT_RELEASE_LAST_FAIL_TS >= 6 )) || return 0
  if [ -f "$ELECT_RELEASE_FILE" ] &&
      IFS='|' read -r last_ts last_uuid last_addrs < "$ELECT_RELEASE_FILE" &&
      [[ $last_ts =~ ^[0-9]+$ ]] &&
      [ "$last_uuid" = "$WSREP_UUID" ] && [ "$last_addrs" = "$WSREP_INCOMING" ] &&
      (( now - last_ts < GALERA_ELECT_RELEASE_INTERVAL_SECONDS )); then
    return 0
  fi
  _release_healthy &
  ELECT_RELEASE_BG_PID=$!
}

# kbagent consumes these two files on the PVC. Keep the heartbeat independent
# of the API server and start the socketless self-heal timer only after recovery.
_watch_galera() {
  set +e
  local SOCK="$1" ELECT_RELEASE_BG_PID="" ELECT_RELEASE_LAST_FAIL_TS=0
  local ELECT_RELEASE_FILE="$GALERA_RUNTIME_STATE_DIR/.galera-elect-release-${POD_UID:-default}"
  NON_PRIMARY_COUNT=0
  NON_PRIMARY_THRESHOLD=30  # 30 × 3s = 90s
  NO_SOCKET_COUNT=0
  NO_SOCKET_THRESHOLD="${GALERA_SOCKETLESS_MARIADBD_THRESHOLD:-30}"  # 30 × 3s = 90s
  while true; do
    # The graceful-shutdown guard lives inside _restart_mariadbd_for_self_heal
    # so every self-heal call site is covered (and unit-testable): while
    # .galera-shutting-down exists the helper no-ops instead of SIGKILLing
    # mariadbd mid clean-shutdown.
    STATE=""
    CLUSTER_STATUS=""
    if [ -S "${SOCK}" ]; then
      NO_SOCKET_COUNT=0
      _read_wsrep_status
    fi
    if [ "${STATE}" = "4" ] && [ "${CLUSTER_STATUS}" = "Primary" ]; then
      _complete_prior_graceful_shutdown_evidence \
        || echo "Galera startup: retry-pending bootstrap authority completion deferred; watcher will retry."
      printf "primary" > "${DATA_DIR}/.galera-role.tmp" \
        && chown mysql:mysql "${DATA_DIR}/.galera-role.tmp" 2>/dev/null \
        && mv "${DATA_DIR}/.galera-role.tmp" "${DATA_DIR}/.galera-role"
      # Re-touch .galera-synced every tick (not once): the roleprobe and
      # memberJoin freshness gates reject markers older than 30s to detect a
      # dead writer, so a live-and-synced node MUST keep refreshing the
      # marker's mtime or memberJoin would wrongly report it stale and never
      # close.
      touch "${DATA_DIR}/.galera-synced"
      chown mysql:mysql "${DATA_DIR}/.galera-synced" 2>/dev/null || true
      NON_PRIMARY_COUNT=0
    else
      rm -f "${DATA_DIR}/.galera-synced" 2>/dev/null || true
      printf "secondary" > "${DATA_DIR}/.galera-role.tmp" \
        && chown mysql:mysql "${DATA_DIR}/.galera-role.tmp" 2>/dev/null \
        && mv "${DATA_DIR}/.galera-role.tmp" "${DATA_DIR}/.galera-role"
      if [ -S "${SOCK}" ] && [ -n "${CLUSTER_STATUS}" ] && [ "${CLUSTER_STATUS}" != "Primary" ]; then
        NON_PRIMARY_COUNT=$((NON_PRIMARY_COUNT + 1))
        if [ ${NON_PRIMARY_COUNT} -ge ${NON_PRIMARY_THRESHOLD} ]; then
          _restart_mariadbd_for_self_heal "wsrep_cluster_status=${CLUSTER_STATUS} for $((NON_PRIMARY_COUNT * 3))s"
          NON_PRIMARY_COUNT=0
        fi
      elif [ -f "${DATA_DIR}/sst_in_progress" ] || pgrep -f 'wsrep_sst_' >/dev/null 2>&1; then
        # A joiner performing SST (State Snapshot Transfer) runs mariadbd
        # WITHOUT a SQL socket until the transfer completes. A large-dataset
        # rsync/mariabackup SST can take much longer than the socketless
        # threshold, so killing mariadbd here would abort a healthy SST,
        # restart, and abort it again — permanent non-convergence, and each
        # round re-blocks the donor. The Galera SST-in-progress marker
        # (${DATA_DIR}/sst_in_progress, created by wsrep_sst_common) and a
        # live wsrep_sst_* helper process both mean SST is underway, not a
        # stall. Do not count these ticks toward the socketless kill.
        NO_SOCKET_COUNT=0
      else
        NON_PRIMARY_COUNT=0
        if pgrep -x mariadbd >/dev/null 2>&1 || pidof mariadbd >/dev/null 2>&1; then
          NO_SOCKET_COUNT=$((NO_SOCKET_COUNT + 1))
          if [ ${NO_SOCKET_COUNT} -ge ${NO_SOCKET_THRESHOLD} ]; then
            _restart_mariadbd_for_self_heal "mariadbd running without ${SOCK} for $((NO_SOCKET_COUNT * 3))s" socketless
            NO_SOCKET_COUNT=0
          fi
        else
          NO_SOCKET_COUNT=0
        fi
      fi
    fi
    if _path_exists "$GALERA_SYNCERCTL_BIN"; then _elect_release_tick; fi
    sleep 3
  done
}

_prepare_data_dir() {
  setup_data_dir || return 1
  _report_previous_prestop_outcome
  _capture_prior_graceful_shutdown_evidence || return 1

  # Do NOT persist wsrep_sst_auth. It is only consumed by the mariabackup/
  # xtrabackup/mysqldump SST methods; this addon uses `wsrep_sst_method = rsync`
  # (config/mariadb-galera.tpl), which does not authenticate via wsrep_sst_auth,
  # so the credential was unused. Worse, it was written to DATA_DIR — a
  # `needSnapshot: true` volume — so the plaintext root password rode into every
  # volume snapshot / backup. Remove any stale file left by a previous chart
  # version; do not recreate it.
  remove_stale_galera_sst_auth
}

main() {
  local cluster_address elect_enabled=0
  cluster_address=$(build_cluster_address)
  local wsrep_args=(
    "--wsrep-cluster-address=${cluster_address}"
    "--wsrep-cluster-name=${CLUSTER_NAME:-mariadb-galera}"
    "--wsrep-node-name=${POD_NAME}"
    "--wsrep-node-address=${POD_IP:-127.0.0.1}"
  )

  if _path_exists "$GALERA_SYNCERCTL_BIN"; then
    elect_enabled=1
    _wait_for_election || return 1
  else
    _prepare_data_dir || return 1
    _clear_stale_markers_on_start || true
  fi

  _watch_galera /run/mysqld/mysqld.sock &
  GALERA_WATCHER_PID=$!
  if [ "$elect_enabled" = 0 ]; then
    # Old ComponentDefinitions lack the tool and retain local bootstrap rules.
    if should_bootstrap; then
      echo "Starting Galera cluster bootstrap (--wsrep-new-cluster)..."
      wsrep_args+=(--wsrep-new-cluster)
    else
      if [ -n "${GALERA_BOOTSTRAP_DEFER_REASON:-}" ]; then
        echo "Galera bootstrap deferred: ${GALERA_BOOTSTRAP_DEFER_REASON}"
        exit 1
      fi
      if [ "${POD_NAME##*-}" != 0 ]; then
        _wait_for_primary_peer
      fi
      echo "Joining Galera cluster at ${cluster_address}..."
    fi
  fi
  _run_mariadbd "${wsrep_args[@]}"
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

main "$@"
