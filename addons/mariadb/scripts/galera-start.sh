#!/bin/bash
set -eo pipefail

DATA_DIR="${DATA_DIR:-/var/lib/mysql}"
GALERA_CONF_FILE="${GALERA_CONF_FILE:-/etc/mysql/conf.d/my.cnf}"
SST_RUN_DIR="${SST_RUN_DIR:-/run/mariadb-sst}"
GALERA_CGROUP_V2_MEM_MAX="${GALERA_CGROUP_V2_MEM_MAX:-/sys/fs/cgroup/memory.max}"
GALERA_CGROUP_V1_MEM_LIMIT="${GALERA_CGROUP_V1_MEM_LIMIT:-/sys/fs/cgroup/memory/memory.limit_in_bytes}"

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
      local cluster_status="" _attempt
      for _attempt in 1 2 3; do
        cluster_status=$(MYSQL_PWD="$MARIADB_ROOT_PASSWORD" timeout 5 mariadb \
          -u"${MARIADB_ROOT_USER}" \
          -h "${peer}" -P3306 --ssl=0 -N -s \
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

setup_data_dir() {
  mkdir -p "${DATA_DIR}"/{log,binlog,tmp}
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

# Read the last matching option without rewriting its value. A missing file is
# normal on older clusters, but a parser failure must stop startup.
_galera_cnf_value() {
  local key="$1" defaults
  shift
  [ -f "$GALERA_CONF_FILE" ] || return 0
  defaults=$(my_print_defaults --defaults-file="$GALERA_CONF_FILE" "$@") || return 1
  printf '%s\n' "$defaults" | awk -v key="$key" '
    /^--.*=/ {
      eq = index($0, "=")
      name = substr($0, 3, eq - 3)
      gsub(/_/, "-", name)
      sub(/^loose-/, "", name)
      if (name == key) value = substr($0, eq + 1)
    }
    END { print value }
  '
}

resolve_effective_sst_method() {
  local method
  method=$(_galera_cnf_value wsrep-sst-method mysqld server mariadb mariadbd galera) || return 1
  printf '%s\n' "${method:-rsync}"
}

_cnf_has_option() {
  local value
  value=$(_galera_cnf_value "$@") || return 2
  [ -n "$value" ]
}

compute_sst_use_memory() {
  if [ -n "${GALERA_SST_USE_MEMORY:-}" ]; then
    [[ "$GALERA_SST_USE_MEMORY" =~ ^[1-9][0-9]*[KkMmGg]?$ ]] || return 1
    printf '%s\n' "$GALERA_SST_USE_MEMORY"
    return
  fi

  local file limit limit_mib target_mib
  for file in "$GALERA_CGROUP_V2_MEM_MAX" "$GALERA_CGROUP_V1_MEM_LIMIT"; do
    [ -r "$file" ] || continue
    limit=$(cat "$file") || continue
    # Ignore "max" and v1 unlimited sentinels before doing signed arithmetic.
    [[ "$limit" =~ ^[1-9][0-9]{0,15}$ ]] && [ "$limit" -lt 1125899906842624 ] || continue
    limit_mib=$((limit / 1048576))
    target_mib=$((limit_mib * 15 / 100 / 8 * 8))
    if [ "$target_mib" -lt 64 ]; then target_mib=64; fi
    if [ "$target_mib" -gt 512 ]; then target_mib=512; fi
    printf '%sM\n' "$target_mib"
    return
  done
  echo 128M
}

# Keep the INI and SQL interpretations of the credentials identical.
_validate_sst_credentials() (
  LC_ALL=C
  [ -n "${MARIADB_SST_USER:-}" ] && [ -n "${MARIADB_SST_PASSWORD:-}" ] || return 1
  case "$MARIADB_SST_USER" in *:*) return 1 ;; esac
  case "$MARIADB_SST_USER$MARIADB_SST_PASSWORD" in
    *[[:cntrl:][:space:]]*|*'#'*|*';'*|*'\'*|*'"'*|*"'"*|*'`'*) return 1 ;;
  esac
)

_ensure_sst_run_dir() {
  # The initdb hook needs write access to the directory to unlink its SQL.
  # Mode 0711 lets kbagent stat the reconciliation marker without listing files.
  mkdir -p "$SST_RUN_DIR" && chmod 0711 "$SST_RUN_DIR" || return 1
  if [ "$(id -u)" = 0 ]; then chown mysql:mysql "$SST_RUN_DIR" || return 1; fi
}

_write_sst_file() (
  local file="$1"
  shift
  umask 077
  rm -f "$file" || return 1
  printf '%s\n' "$@" > "$file" || return 1
  chmod 0600 "$file" || return 1
  if [ "$(id -u)" = 0 ]; then chown mysql:mysql "$file" || return 1; fi
)

_sql_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e "s/'/''/g"
}

_sst_user_sql() {
  local user password account
  user=$(_sql_escape "$MARIADB_SST_USER") || return 1
  password=$(_sql_escape "$MARIADB_SST_PASSWORD") || return 1
  account="'$user'@'localhost'"
  printf '%s\n' \
    "CREATE USER IF NOT EXISTS $account IDENTIFIED BY '$password';" \
    "ALTER USER $account IDENTIFIED BY '$password';" \
    "ALTER USER $account ACCOUNT UNLOCK;" \
    "GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO $account;" \
    "FLUSH PRIVILEGES;"
}

prepare_sst_initdb_sql() {
  local file="$SST_RUN_DIR/init-sst-user.sql" sql
  if [ -d "$DATA_DIR/mysql" ] || [ -z "${MARIADB_SST_USER:-}" ] || [ -z "${MARIADB_SST_PASSWORD:-}" ]; then
    rm -f "$file"
    return
  fi
  _validate_sst_credentials && _ensure_sst_run_dir || return 1
  sql=$(_sst_user_sql) || return 1
  _write_sst_file "$file" \
    "SET SESSION sql_log_bin=0;" \
    "SET SESSION sql_log_off=1;" \
    "SET SESSION slow_query_log=0;" \
    "$sql" \
    "SET SESSION slow_query_log=DEFAULT;" \
    "SET SESSION sql_log_off=0;" \
    "SET SESSION sql_log_bin=1;"
}

generate_sst_cnf() {
  local memory threads="${GALERA_SST_BACKUP_THREADS:-}"
  local options=()
  _validate_sst_credentials || return 1
  if [ -n "$threads" ]; then [[ "$threads" =~ ^[1-9][0-9]*$ ]] || return 1; fi
  _ensure_sst_run_dir || return 1

  # Match the groups read by wsrep_sst_mariabackup. An extra file takes
  # precedence over my.cnf, so only supply options the operator left unset.
  _cnf_has_option cpat sst || {
    [ "$?" = 1 ] || return 1
    # Keep upstream exclusions, probe and shutdown markers, and non-database
    # directories on the flat PVC. GNU find's Emacs regex needs a literal \+.
    options+=('cpat = .*\.pem$\|.*galera\.cache$\|.*sst_in_progress$\|.*\.sst$\|.*gvwstate\.dat$\|.*grastate\.dat$\|.*\.err$\|.*\.log$\|.*RPM_UPGRADE_MARKER$\|.*RPM_UPGRADE_HISTORY$\|.*/\.galera-role$\|.*/\.galera-role\.tmp$\|.*/\.galera-synced$\|.*/\.galera-shutting-down$\|.*/\.galera-bootstrap-pending$\|.*/lost\+found$\|.*/log$\|.*/binlog$\|.*/tmp$')
  }
  _cnf_has_option use-memory sst xtrabackup mariabackup || {
    [ "$?" = 1 ] || return 1
    memory=$(compute_sst_use_memory) || return 1
    options+=("use-memory = $memory")
  }
  _cnf_has_option backup-threads mysqld server mariadb mariadbd galera sst xtrabackup mariabackup || {
    [ "$?" = 1 ] || return 1
    if [ -n "$threads" ]; then options+=("backup-threads = $threads"); fi
  }
  local lines=('[mysqld]' "wsrep_sst_auth = $MARIADB_SST_USER:$MARIADB_SST_PASSWORD")
  if [ "${#options[@]}" -gt 0 ]; then lines+=('[sst]' "${options[@]}"); fi
  _write_sst_file "$SST_RUN_DIR/sst.cnf" "${lines[@]}"
}

remove_stale_memory_sst_cnf() {
  # An emptyDir survives container restarts, including a switch back to rsync.
  local file="$SST_RUN_DIR/sst.cnf"
  [ -e "$file" ] || [ -L "$file" ] || return 0
  rm -f "$file" && [ ! -e "$file" ] && [ ! -L "$file" ]
}

prepare_sst_reconcile_marker() {
  local file="$SST_RUN_DIR/.sst-user-reconciling"
  if [ -z "${MARIADB_SST_USER:-}" ] || [ -z "${MARIADB_SST_PASSWORD:-}" ]; then
    rm -f "$file"
    return 0
  fi
  _ensure_sst_run_dir && : > "$file"
}

_sst_user_grants_ok() {
  MYSQL_PWD="$MARIADB_SST_PASSWORD" timeout 2 mariadb --protocol=socket -S "$1" \
    -u"$MARIADB_SST_USER" -N -s -e "SHOW GRANTS FOR CURRENT_USER();" 2>/dev/null |
    awk -v user="$MARIADB_SST_USER" '
      function matches(q, target, pos, nextchar) {
        target = " ON *.* TO " q user q "@" q "localhost" q
        pos = index($0, target)
        if (!pos) return 0
        nextchar = substr($0, pos + length(target), 1)
        return nextchar == "" || nextchar == " "
      }
      /^GRANT / && (matches("`") || matches("\047") || matches("\"")) {
        grants = substr($0, 7, index($0, " ON *.* TO ") - 7)
        if (grants ~ /(^|, *)RELOAD(,|$)/ && grants ~ /(^|, *)PROCESS(,|$)/ &&
            grants ~ /(^|, *)LOCK TABLES(,|$)/ && grants ~ /(^|, *)BINLOG MONITOR(,|$)/) ok = 1
      }
      END { exit !ok }'
}

# One step per Primary/Synced tick. Return 0 when ready, 1 to retry, 2 to stop.
ensure_sst_user_once() {
  local sock="${1:-/run/mysqld/mysqld.sock}" sql backoff
  local max_attempts="${GALERA_SST_USER_MAX_ATTEMPTS:-5}"
  if [ -z "${MARIADB_SST_USER:-}" ] || [ -z "${MARIADB_SST_PASSWORD:-}" ]; then
    rm -f "$SST_RUN_DIR/.sst-user-reconciling"
    return 0
  fi
  if ! _validate_sst_credentials; then
    echo "Galera watcher: WARNING: invalid SST credentials; stopping automatic retries." >&2
    rm -f "$SST_RUN_DIR/.sst-user-reconciling"
    return 2
  fi

  SST_USER_TICK=$(( ${SST_USER_TICK:-0} + 1 ))
  SST_USER_ATTEMPTS="${SST_USER_ATTEMPTS:-0}"
  [ "$SST_USER_TICK" -ge "${SST_USER_NEXT_TICK:-0}" ] || return 1
  if _sst_user_grants_ok "$sock"; then
    rm -f "$SST_RUN_DIR/.sst-user-reconciling"
    return 0
  fi

  # Budget at most three 2s socket calls. Keep passwords out of galera.cache,
  # the binlog, general and slow query logs by reconciling locally per pod.
  sql=$(_sst_user_sql) || return 1
  printf '%s\n' \
    "SET SESSION wsrep_on=OFF;" \
    "SET SESSION sql_log_bin=0;" \
    "SET SESSION sql_log_off=1;" \
    "SET SESSION slow_query_log=0;" \
    "$sql" | MYSQL_PWD="$MARIADB_ROOT_PASSWORD" timeout 2 mariadb \
    --protocol=socket --skip-print-query-on-error -S "$sock" -u"${MARIADB_ROOT_USER:-root}" 2>/dev/null || true
  if _sst_user_grants_ok "$sock"; then
    rm -f "$SST_RUN_DIR/.sst-user-reconciling"
    return 0
  fi

  SST_USER_ATTEMPTS=$((SST_USER_ATTEMPTS + 1))
  if [ "$SST_USER_ATTEMPTS" -ge "$max_attempts" ]; then
    echo "Galera watcher: WARNING: failed to reconcile local SST account after $SST_USER_ATTEMPTS attempts; stopping automatic retries." >&2
    rm -f "$SST_RUN_DIR/.sst-user-reconciling"
    return 2
  fi
  backoff=$((SST_USER_ATTEMPTS >= 4 ? 8 : 1 << (SST_USER_ATTEMPTS - 1)))
  SST_USER_NEXT_TICK=$((SST_USER_TICK + backoff))
  return 1
}

main() {
  trap 'exit 143' TERM
  trap 'exit 130' INT
  setup_data_dir
  _report_previous_prestop_outcome
  _capture_prior_graceful_shutdown_evidence
  rm -f "${DATA_DIR}/sst_in_progress" 2>/dev/null || true

  local cluster_address
  cluster_address=$(build_cluster_address)

  # Never persist SST credentials on the snapshot volume. Only mariabackup
  # needs wsrep_sst_auth, supplied via the memory-backed SST_RUN_DIR.
  remove_stale_galera_sst_auth || return 1
  local effective_sst_method wsrep_args
  effective_sst_method=$(resolve_effective_sst_method) || return 1
  prepare_sst_initdb_sql || return 1
  if [ "$effective_sst_method" = mariabackup ]; then
    generate_sst_cnf || return 1
    # Keep the donor from backing up non-database directories as empty schemas.
    wsrep_args=(
      "--defaults-extra-file=${SST_RUN_DIR}/sst.cnf"
      "--ignore-db-dirs=lost+found"
      "--ignore-db-dirs=log"
      "--ignore-db-dirs=binlog"
      "--ignore-db-dirs=tmp"
    )
  else
    remove_stale_memory_sst_cnf || return 1
    wsrep_args=()
  fi
  prepare_sst_reconcile_marker || return 1

  wsrep_args+=(
    "--wsrep-cluster-address=${cluster_address}"
    "--wsrep-cluster-name=${CLUSTER_NAME:-mariadb-galera}"
    "--wsrep-node-name=${POD_NAME}"
    "--wsrep-node-address=${POD_IP:-127.0.0.1}"
  )

  # Background watcher: persistently write current Galera role/state to files
  # under DATA_DIR. The kbagent sidecar (kubeblocks-tools image) has no mariadb
  # client binary, so it cannot query wsrep_local_state directly. The new KB
  # main API also dropped ExecAction.container, which means probe/action scripts
  # always run inside kbagent — never inside the mariadb container. Therefore
  # the only working pattern is: data plane writes role to a shared file, and
  # the kbagent-side probe reads that file.
  #
  # Files written:
  #   ${DATA_DIR}/.galera-role    — "primary" when wsrep_local_state=4, otherwise "secondary"
  #   ${DATA_DIR}/.galera-synced  — touched once after first time state reaches 4
  #
  # The watcher must be tolerant of failures (mariadbd not yet listening,
  # transient socket errors, SST in progress). Disable set -e inside the
  # subshell so a single failed query never kills the loop. Run forever
  # so role flapping (state transitions Synced → Donor/Joining → Synced)
  # is reflected in the file in near real time.
  #
  # Self-healing: if wsrep_cluster_status stays non-Primary/Disconnected for
  # 90s after the socket is available, the node is stuck in a dead partition.
  # If mariadbd is running for 90s without creating the local socket, it is
  # possibly stuck before SQL accept readiness. Rule out SST and InnoDB
  # recovery before forcing a restart.
  # In both cases, kill mariadbd so the container restarts and re-evaluates
  # whether to join the current Primary component (e.g.
  # pod-1/2 formed a 2-node non-Primary group after losing pod-0 mid-SST
  # during a TOCTOU race in parallel restart). Kill mariadbd to force a
  # container restart; galera-start.sh will re-evaluate and join the now-
  # stable Primary cluster.
  (
    set +e
    # Clear stale role/liveness markers on start. Bootstrap election evidence
    # remains retry-pending until this watcher observes Primary convergence.
    _clear_stale_markers_on_start
    SOCK=/run/mysqld/mysqld.sock
    SYNCED_ONCE=0
    SST_USER_ENSURED=0
    SST_USER_TICK=0
    SST_USER_NEXT_TICK=0
    SST_USER_ATTEMPTS=0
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
        STATE=$(MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb "-u${MARIADB_ROOT_USER}" \
          -S "${SOCK}" -N -s \
          -e "SHOW STATUS LIKE 'wsrep_local_state';" 2>/dev/null \
          | awk '{print $2}')
        CLUSTER_STATUS=$(MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb "-u${MARIADB_ROOT_USER}" \
          -S "${SOCK}" -N -s \
          -e "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null \
          | awk '{print $2}')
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
        # close. SYNCED_ONCE only gates the one-time "first reached Synced" log.
        touch "${DATA_DIR}/.galera-synced"
        chown mysql:mysql "${DATA_DIR}/.galera-synced" 2>/dev/null || true
        # Reconcile after a restore and prepare existing rsync clusters for migration.
        if [ "$SST_USER_ENSURED" = 0 ]; then
          sst_rc=0
          ensure_sst_user_once "$SOCK" || sst_rc=$?
          case "$sst_rc" in
            0) SST_USER_ENSURED=1; unset MARIADB_SST_PASSWORD ;;
            2) SST_USER_ENSURED=-1; unset MARIADB_SST_PASSWORD ;;
          esac
        fi
        if [ "${SYNCED_ONCE}" = "0" ]; then
          SYNCED_ONCE=1
        fi
        NON_PRIMARY_COUNT=0
      else
        rm -f "${DATA_DIR}/.galera-synced" 2>/dev/null || true
        SYNCED_ONCE=0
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
      sleep 3
    done
  ) &

  unset MARIADB_SST_PASSWORD
  local bootstrap_mode=0
  if should_bootstrap; then
    bootstrap_mode=1
  fi

  if [ "${bootstrap_mode}" = "1" ]; then
    echo "Starting Galera cluster bootstrap (--wsrep-new-cluster)..."
    _run_mariadbd "${wsrep_args[@]}" --wsrep-new-cluster
  else
    if [ -n "${GALERA_BOOTSTRAP_DEFER_REASON:-}" ]; then
      echo "Galera bootstrap deferred: ${GALERA_BOOTSTRAP_DEFER_REASON}"
      exit 1
    fi
    local pod_index="${POD_NAME##*-}"
    if [ "$pod_index" != "0" ]; then
      _wait_for_primary_peer
    fi
    echo "Joining Galera cluster at ${cluster_address}..."
    _run_mariadbd "${wsrep_args[@]}"
  fi
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

main "$@"
