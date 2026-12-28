#!/bin/bash
set -eo pipefail

DATA_DIR="${DATA_DIR:-/var/lib/mysql}"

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

# All peer checks use the same normalized membership. Do not count
# repeated entries or confuse pod-1 with pod-10.
_remote_peers() {
  printf '%s\n' "${PEER_FQDNS:-}" | awk -v self="$POD_NAME" '
    BEGIN { RS = ","; self = tolower(self) }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      peer = tolower($0)
      split(peer, parts, ".")
      if (parts[1] != "" && parts[1] != self && !seen[parts[1]]++) print peer
    }'
}

_peer_list_has_self() {
  [ -n "${POD_NAME:-}" ] || return 1
  printf '%s\n' "${PEER_FQDNS:-}" | awk -v self="$POD_NAME" '
    BEGIN { RS = ","; self = tolower(self) }
    {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      split(tolower($0), parts, ".")
      if (parts[1] == self) found = 1
    }
    END { exit !found }'
}

_complete_membership() {
  [ -n "${POD_NAME:-}" ] || return 1
  [[ ${COMPONENT_REPLICAS:-} =~ ^[0-9]+$ ]] || return 1
  if [ "$COMPONENT_REPLICAS" -eq 1 ]; then
    # Distinguish an explicit self-only list from missing or stale membership.
    [ "$1" -eq 0 ] && _peer_list_has_self
  else
    [ "$COMPONENT_REPLICAS" -ge 2 ] && [ "$1" -gt 0 ] &&
      [ "$(($1 + 1))" -ge "$COMPONENT_REPLICAS" ]
  fi
}

_has_complete_membership() {
  local count=0
  while IFS= read -r _; do count=$((count + 1)); done < <(_remote_peers)
  _complete_membership "$count"
}

# Query wsrep_cluster_status on every peer. Only an explicit
# non-Primary answer from every remote peer proves that no Primary is visible.
# A DNS/TCP failure is uncertainty, not evidence that the peer is absent: the
# failed path may be a network partition hiding a still-writable Primary.
_any_peer_alive() {
  local quiet="${1:-}"
  GALERA_PEER_OBSERVATION="uncertain"
  export GALERA_PEER_OBSERVATION
  local peer remote_peer_count=0 non_primary_peer_count=0
  while IFS= read -r peer; do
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
      local cluster_status="" raw_status="" status_rc=0 _key="" _val="" _extra="" _attempt
      for _attempt in 1 2 3; do
        cluster_status=""
        status_rc=0
        raw_status=$(timeout 5 mariadb \
          -u"${MARIADB_ROOT_USER}" -p"${MARIADB_ROOT_PASSWORD}" \
          -h "${peer}" -P3306 --ssl=0 -N -s \
          -e "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null) || status_rc=$?
        while read -r _key _val _extra; do
          if [ "${_key}" = "wsrep_cluster_status" ] && [ -n "${_val}" ] && [ -z "${_extra}" ]; then
            [ "${cluster_status}" = "Primary" ] || cluster_status="${_val}"
          fi
        done <<< "${raw_status}"
        if [ "${status_rc}" -ne 0 ] && [ "${cluster_status}" != "Primary" ]; then
          cluster_status=""
        fi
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
        continue
      fi
      # Non-empty, non-Primary (e.g. non-Primary / Disconnected): a definitive
      # answer that the peer is not in a functioning cluster — safe to skip.
      non_primary_peer_count=$((non_primary_peer_count + 1))
      [ -z "${quiet}" ] && echo "Peer ${peer} port 3306 open but wsrep_cluster_status=${cluster_status} (not Primary, skipping)."
    else
      [ -z "${quiet}" ] && echo "Peer ${peer} TCP reachability is uncertain; treating as possibly alive to avoid split-brain bootstrap."
    fi
  done < <(_remote_peers)
  if ! _complete_membership "$remote_peer_count"; then
    [ -z "$quiet" ] && echo "Peer membership uncertain: $remote_peer_count unique remote peers, replicas=${COMPONENT_REPLICAS:-unknown}."
    return 0
  fi
  if [ "$non_primary_peer_count" -eq "$remote_peer_count" ]; then
    GALERA_PEER_OBSERVATION=non-primary
    return 1
  fi
  [ -z "$quiet" ] && echo "No explicit Primary was observed and at least one remote peer is uncertain; refusing automatic bootstrap."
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

_valid_uuid() {
  [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] &&
    [ "$1" != 00000000-0000-0000-0000-000000000000 ]
}

_lowercase() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Read only regular files. A damaged or missing field cannot elect this PVC.
_read_grastate() {
  local file="$DATA_DIR/grastate.dat" line key value seen=" "
  GRA_UUID="" GRA_SEQNO="" GRA_STB=""
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      uuid:*|seqno:*|safe_to_bootstrap:*)
        [[ $line =~ ^([^:]+):[[:space:]]+([^[:space:]]+)[[:space:]]*$ ]] || return 1
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        [[ $seen != *" $key "* ]] || return 1
        seen="$seen$key "
        case "$key" in
          uuid) GRA_UUID=$(_lowercase "$value") ;;
          seqno) GRA_SEQNO=$value ;;
          safe_to_bootstrap) GRA_STB=$value ;;
        esac ;;
    esac
  done < "$file" || return 1
  _valid_uuid "$GRA_UUID" && [[ $GRA_SEQNO =~ ^[0-9]+$ ]] && [ "$GRA_STB" = 1 ]
}

# MariaDB may append a comma and GTID. Only the final position counts.
_recovered_position() {
  awk '/Recovered position:/ {
    sub(/^.*Recovered position:[[:space:]]*/, "")
    sub(/,.*/, "")
    sub(/[[:space:]]+$/, "")
    position = $0
  } END { print position }'
}

_wsrep_recover_seqno() {
  local position
  position=$(timeout -s KILL 60 mariadbd --user=mysql --datadir="$DATA_DIR" --wsrep-cluster-address=gcomm:// --wsrep-recover 2>&1 |
    _recovered_position) || position=""
  position=${position##*:}
  echo "wsrep-recover: seqno=${position:-unknown}"
}

_verify_wsrep_recovered_position() {
  local position
  position=$(timeout -s KILL 60 mariadbd --user=mysql --datadir="$DATA_DIR" --wsrep-cluster-address=gcomm:// --wsrep-recover 2>&1 |
    _recovered_position) || return 1
  [ "$(_lowercase "${position%:*}")" = "$GRA_UUID" ] &&
    [ "${position##*:}" = "$GRA_SEQNO" ]
}

_mariadbd_pids() {
  pidof mariadbd 2>/dev/null || pgrep -x mariadbd 2>/dev/null || true
}

_exists() { [ -e "$1" ] || [ -L "$1" ]; }

_empty_data_dir() {
  ! _exists "$DATA_DIR/grastate.dat" && [ ! -d "$DATA_DIR/mysql" ] && [ ! -L "$DATA_DIR/mysql" ]
}

# A pending record is data, never shell input. A legacy empty file (including
# a crash during revocation) is intentionally invalid and cannot grant a retry.
_read_pending() {
  local file="$DATA_DIR/.galera-bootstrap-pending" key val seen=" "
  PENDING_UUID="" PENDING_BASE="" PENDING_VERIFY="" PENDING_INIT="" PENDING_REVOKED=""
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  # read drops a trailing IFS delimiter, so reject extra separators first.
  if grep -q '=.*=' "$file"; then return 1; fi
  while IFS='=' read -r key val || [ -n "$key" ]; do
    [[ $seen != *" $key "* ]] || return 1
    seen="$seen$key "
    case "$key" in
      version) [ "$val" = 1 ] || return 1 ;;
      init) [ "$val" = 1 ] || return 1; PENDING_INIT=1 ;;
      uuid) _valid_uuid "$val" || return 1; PENDING_UUID=$val ;;
      base) [[ $val =~ ^[0-9]+$ ]] || return 1; PENDING_BASE=$val ;;
      verify) [[ $val =~ ^[01]$ ]] || return 1; PENDING_VERIFY=$val ;;
      revoked) [[ $val =~ ^[01]$ ]] || return 1; PENDING_REVOKED=$val ;;
      *) return 1 ;;
    esac
  done < "$file" || return 1
  [[ $seen = *" version "* ]] && [ -n "$PENDING_REVOKED" ] || return 1
  if [ "$PENDING_INIT" = 1 ]; then
    [ -z "$PENDING_UUID$PENDING_BASE$PENDING_VERIFY" ]
  else
    [ -n "$PENDING_UUID" ] && [ -n "$PENDING_BASE" ] && [ -n "$PENDING_VERIFY" ]
  fi
}

_fsync_path() { sync "$@"; }

_remove_marker() {
  if ! rm -f "$1" || _exists "$1" || ! _fsync_path "$DATA_DIR"; then
    echo "Galera startup failed: could not durably remove $1" >&2
    return 1
  fi
}

_pending_contents() {
  if [ "$PENDING_INIT" = 1 ]; then
    printf 'version=1\ninit=1\nrevoked=%s\n' "$1"
  else
    printf 'version=1\nuuid=%s\nbase=%s\nverify=%s\nrevoked=%s\n' \
      "$PENDING_UUID" "$PENDING_BASE" "$PENDING_VERIFY" "$1"
  fi
}

# Keep the original record in memory while the on-disk copy is suspended.
_write_pending() {
  local marker="$DATA_DIR/.galera-bootstrap-pending" tmp="$DATA_DIR/.galera-bootstrap-pending.tmp.$$"
  if [ -L "$tmp" ] || [ -d "$marker" ] ||
    ! _pending_contents "$1" > "$tmp" || ! _fsync_path "$tmp" ||
    ! mv -f "$tmp" "$marker"; then
    rm -f "$tmp" || :
    echo "Galera startup failed: could not persist bootstrap authority" >&2
    return 1
  fi
  if ! _fsync_path "$DATA_DIR"; then
    # The rename is already visible to the next container. Fence the grant
    # unless capture still owns the shutdown marker and must replay it.
    if [ "$1" = 0 ] && [ "${2:-}" != capture ]; then
      _revoke_pending || :
    fi
    echo "Galera startup failed: could not sync bootstrap authority directory" >&2
    return 1
  fi
}

# Destroy the old grant in place before allocating a replacement. A failure
# after this barrier leaves either an empty file or a durable revoked record.
_revoke_pending() {
  local marker="$DATA_DIR/.galera-bootstrap-pending"
  if [ ! -f "$marker" ] || [ -L "$marker" ] ||
    ! : > "$marker" || ! _fsync_path "$marker"; then
    echo "Galera startup failed: could not suspend bootstrap authority" >&2
    return 1
  fi
  _write_pending 1
}

_new_pending() {
  PENDING_INIT=
  PENDING_UUID=$GRA_UUID
  PENDING_BASE=$GRA_SEQNO
  PENDING_VERIFY=$1
  _write_pending 0 "${2:-}"
}

# preStop can run before SQL shutdown has even started. Only a clean disk
# and a matching record with an unchanged base can reuse a first election.
_capture_prior_graceful_shutdown_evidence() {
  local shutdown="$DATA_DIR/.galera-shutting-down" marker="$DATA_DIR/.galera-bootstrap-pending"
  local valid=0 match=0
  export GALERA_BOOTSTRAP_CATEGORY=none GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
  if _empty_data_dir; then
    if _exists "$marker"; then _remove_marker "$marker" || return 1; fi
  else
    if _read_pending; then valid=1; fi
    if ! _read_grastate; then
      # Preserve history even if this node rejoins as a follower and later
      # becomes the last member to shut down before full convergence.
      if [ "$valid" = 1 ] && [ "$PENDING_REVOKED" = 0 ]; then
        _revoke_pending || return 1
      fi
    elif ! _exists "$marker"; then
      if _exists "$shutdown"; then
        _new_pending 0 capture || return 1
        GALERA_BOOTSTRAP_CATEGORY=direct
      fi
    else
      if [ "$valid" = 1 ] && [ "$(_lowercase "$PENDING_UUID")" = "$GRA_UUID" ] &&
        [ "$GRA_SEQNO" -ge "$PENDING_BASE" ]; then
        match=1
      fi
      if [ "$match" = 1 ] && [ "$PENDING_REVOKED" = 0 ] &&
        [ "$PENDING_VERIFY" = 0 ] && [ "$GRA_SEQNO" -eq "$PENDING_BASE" ]; then
        GALERA_BOOTSTRAP_CATEGORY=direct
      elif _exists "$shutdown"; then
        if [ "$match" = 1 ]; then
          PENDING_VERIFY=1
          _write_pending 0 capture || return 1
        else
          _new_pending 1 capture || return 1
        fi
        GALERA_BOOTSTRAP_CATEGORY=verify
      elif [ "$valid" = 1 ] && [ "$PENDING_REVOKED" = 0 ] &&
        { [ "$match" = 1 ] || [ "$PENDING_INIT" = 1 ]; }; then
        GALERA_BOOTSTRAP_CATEGORY=verify
      else
        GALERA_BOOTSTRAP_CATEGORY=revoked
      fi
    fi
  fi
  # Consume the shutdown guard last so an interrupted capture is idempotent.
  if _exists "$shutdown"; then _remove_marker "$shutdown" || return 1; fi
  if [ "$GALERA_BOOTSTRAP_CATEGORY" = direct ]; then GALERA_PRIOR_GRACEFUL_SHUTDOWN=1; fi
}

# Read a set of status fields in one SQL statement. Do not combine values
# from different calls or accept partial stdout from a failed client.
_query_wsrep() {
  local fields=$1 output key value
  shift
  WS_STATUS="" WS_UUID="" WS_COMMITTED="" WS_SIZE="" WS_STATE="" WS_CONF=""
  output=$(MYSQL_PWD="$MARIADB_ROOT_PASSWORD" "$@" "-u$MARIADB_ROOT_USER" -N -s \
    -e "SHOW STATUS WHERE Variable_name IN ($fields);" 2>/dev/null) || return 1
  while read -r key value; do
    case "$key" in
      wsrep_cluster_status) WS_STATUS=$value ;;
      wsrep_cluster_state_uuid) WS_UUID=$(_lowercase "$value") ;;
      wsrep_last_committed) WS_COMMITTED=$value ;;
      wsrep_cluster_size) WS_SIZE=$value ;;
      wsrep_local_state) WS_STATE=$value ;;
      wsrep_cluster_conf_id) WS_CONF=$value ;;
    esac
  done <<< "$output"
}

_verify_peers_non_primary_and_not_ahead() {
  local local_uuid=$1 local_seqno=$2 peer peers=() uncertain=0
  GALERA_PEER_OBSERVATION=uncertain
  while IFS= read -r peer; do peers+=("$peer"); done < <(_remote_peers)
  if ! _complete_membership "${#peers[@]}"; then
    echo "Peer membership uncertain during position recheck."
    return 1
  fi
  # Keep scanning after failures: a later Primary always wins, and evidence
  # of newer or unrelated data permanently fences this attempt.
  for peer in "${peers[@]}"; do
    if ! _query_wsrep "'wsrep_cluster_status','wsrep_cluster_state_uuid','wsrep_last_committed'" \
      timeout 5 mariadb -h "$peer" -P3306 --ssl=0; then
      uncertain=1
      continue
    fi
    if [ "$WS_STATUS" = Primary ]; then
      GALERA_PEER_OBSERVATION=primary
      return 1
    fi
    if { _valid_uuid "$WS_UUID" && [ "$WS_UUID" != "$local_uuid" ]; } ||
      { [[ $WS_COMMITTED =~ ^[0-9]+$ ]] && [ "$WS_COMMITTED" -gt "$local_seqno" ]; }; then
      GALERA_PEER_OBSERVATION=conflict
    elif [ -z "$WS_STATUS" ] || [ "$WS_UUID" != "$local_uuid" ] ||
      ! [[ $WS_COMMITTED =~ ^[0-9]+$ ]] || ! [ "$WS_COMMITTED" -le "$local_seqno" ]; then
      uncertain=1
    fi
  done
  [ "$GALERA_PEER_OBSERVATION" != conflict ] && [ "$uncertain" = 0 ] || return 1
  GALERA_PEER_OBSERVATION=non-primary
}

_same_synced_view() {
  [ "$WS_STATE" = 4 ] && [ "$WS_STATUS" = Primary ] &&
    [ "$WS_UUID" = "$1" ] && [ "$WS_CONF" = "$2" ]
}

# A pod can still have the old replica count during online scale-out.
_view_size_matches_replicas() {
  [[ ${COMPONENT_REPLICAS:-} =~ ^[0-9]+$ ]] && [[ $WS_SIZE =~ ^[0-9]+$ ]] || return 1
  if [ "$COMPONENT_REPLICAS" -eq 1 ]; then
    [ "$WS_SIZE" -eq 1 ]
  else
    [ "$COMPONENT_REPLICAS" -ge 2 ] && [ "$WS_SIZE" -ge "$COMPONENT_REPLICAS" ]
  fi
}

_advance_bootstrap_pending_in_watcher() {
  local marker="$DATA_DIR/.galera-bootstrap-pending" peer peers=() local_uuid local_conf
  local initial_size verified_members=1
  local fields="'wsrep_local_state','wsrep_cluster_status','wsrep_cluster_state_uuid','wsrep_cluster_conf_id'"
  _exists "$marker" && [ "$2" = Primary ] || return 0
  _query_wsrep "'wsrep_cluster_size'" mariadb -S "$SOCK" || return 0
  [[ $WS_SIZE =~ ^[0-9]+$ ]] || return 0
  # A second member revokes the grant even on a donor or during scale-out.
  if [ "$WS_SIZE" -ge 2 ] && _read_pending && [ "$PENDING_REVOKED" = 0 ]; then
    _revoke_pending || return 1
  fi
  [ "$1" = 4 ] && _view_size_matches_replicas || return 0
  initial_size=$WS_SIZE

  _query_wsrep "'wsrep_cluster_state_uuid','wsrep_cluster_conf_id'" mariadb -S "$SOCK" || return 0
  _valid_uuid "$WS_UUID" && [[ $WS_CONF =~ ^[1-9][0-9]*$ ]] &&
    [ "$WS_CONF" != 18446744073709551615 ] || return 0
  local_uuid=$WS_UUID
  local_conf=$WS_CONF
  while IFS= read -r peer; do peers+=("$peer"); done < <(_remote_peers)
  # During scale-out the injected peer list may lag behind the live view.
  _complete_membership "${#peers[@]}" &&
    [ "$((${#peers[@]} + 1))" -ge "$initial_size" ] || return 0
  for peer in "${peers[@]}"; do
    _query_wsrep "$fields" timeout 3 mariadb -h "$peer" -P3306 --ssl=0 &&
      _same_synced_view "$local_uuid" "$local_conf" || return 0
    verified_members=$((verified_members + 1))
  done
  _query_wsrep "$fields,'wsrep_cluster_size'" mariadb -S "$SOCK" || return 0
  # A peer may have joined since the first size check. Revoke even if the
  # local view changed or this node became a donor during the scan.
  if [ "$WS_STATUS" = Primary ] && [[ $WS_SIZE =~ ^[0-9]+$ ]] && [ "$WS_SIZE" -ge 2 ] &&
    _read_pending && [ "$PENDING_REVOKED" = 0 ]; then
    _revoke_pending || return 1
  fi
  _same_synced_view "$local_uuid" "$local_conf" &&
    _view_size_matches_replicas &&
    [ "$verified_members" -ge "$WS_SIZE" ] || return 0
  # After convergence, a failed directory sync does not justify recreating
  # an already unlinked record. If unlink failed the next tick will retry.
  _remove_marker "$marker"
}

# Clear probe markers before election so even a refused restart cannot
# advertise a stale role. Capture and the watcher own the election files.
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

_refuse_bootstrap() {
  export GALERA_BOOTSTRAP_DEFER_REASON="$1"
  echo "Galera bootstrap refused: reason=$1 uuid=${GRA_UUID:-unknown} seqno=${GRA_SEQNO:-unknown} stb=${GRA_STB:-unknown}"
  return 1
}

_join_primary() {
  unset GALERA_BOOTSTRAP_DEFER_REASON
  echo "Peers alive. $POD_NAME will join existing cluster."
  return 1
}

should_bootstrap() {
  local pod_index="${POD_NAME##*-}" clean=0 reason=""
  unset GALERA_BOOTSTRAP_DEFER_REASON
  if ! _exists "$DATA_DIR/grastate.dat"; then
    [ "$pod_index" = 0 ] && _empty_data_dir || return 1
    PENDING_INIT=1
    if ! _write_pending 0; then
      _refuse_bootstrap "failed to persist initial bootstrap authority"
      return 1
    fi
    echo "Fresh cluster, pod-0 will bootstrap."
    return 0
  fi

  if _read_grastate; then clean=1; fi
  # Standalone callers may not have run main's capture yet. On-disk
  # evidence takes precedence over the legacy flag.
  if [ -z "${GALERA_BOOTSTRAP_CATEGORY:-}" ]; then
    if _exists "$DATA_DIR/.galera-shutting-down" || _exists "$DATA_DIR/.galera-bootstrap-pending"; then
      if ! _capture_prior_graceful_shutdown_evidence; then
        _refuse_bootstrap "failed to capture bootstrap authority"
        return 1
      fi
    elif [ "$clean" = 1 ] && [ "${GALERA_PRIOR_GRACEFUL_SHUTDOWN:-0}" = 1 ]; then
      if ! _new_pending 0; then
        _refuse_bootstrap "failed to persist first bootstrap authority"
        return 1
      fi
      GALERA_BOOTSTRAP_CATEGORY=direct
    else
      GALERA_BOOTSTRAP_CATEGORY=none
    fi
  fi

  # Fence before observing any peer. Even a crash immediately after seeing
  # Primary must leave no reusable grant on disk.
  case "$GALERA_BOOTSTRAP_CATEGORY" in
    direct|verify)
      if ! _read_pending || [ "$PENDING_REVOKED" != 0 ] || ! _revoke_pending; then
        _refuse_bootstrap "failed to persist suspended bootstrap authority before peer probe"
        return 1
      fi ;;
    none)
      # A concurrent preStop must not turn this attempt into a direct election on restart.
      if [ "$clean" = 1 ]; then
        PENDING_INIT=
        PENDING_UUID=$GRA_UUID
        PENDING_BASE=$GRA_SEQNO
        PENDING_VERIFY=1
        if ! _write_pending 1; then
          _refuse_bootstrap "failed to persist suspended bootstrap authority before peer probe"
          return 1
        fi
      fi ;;
  esac
  if _any_peer_alive; then
    if [ "${GALERA_PEER_OBSERVATION:-primary}" = primary ]; then
      _join_primary
      return 1
    fi
  else
    GALERA_PEER_OBSERVATION=non-primary
  fi

  if [ "$clean" != 1 ]; then
    # A sole Primary can persist -1/1 while running, including after preStop
    # created its marker. Neither file proves that shutdown finished.
    if [ "$GRA_SEQNO" = -1 ] && [ "$GRA_STB" = 1 ]; then
      _refuse_bootstrap "sole Primary crashed; durable position unproven"
    elif [ "$GRA_STB" != 0 ]; then
      _wsrep_recover_seqno
      _refuse_bootstrap "latest seqno unknown; unsafe or invalid grastate"
    fi
    return 1
  fi

  case "$GALERA_BOOTSTRAP_CATEGORY" in
    direct)
      # A first clean election can tolerate stopped peers only with complete membership.
      if ! _has_complete_membership; then
        reason="peer membership uncertain"
      fi ;;
    verify|none)
      if [ "$GALERA_PEER_OBSERVATION" != non-primary ]; then
        reason="peer reachability uncertain"
      elif ! _verify_wsrep_recovered_position; then
        reason="local recovered position unproven or mismatched"
      elif ! _verify_peers_non_primary_and_not_ahead "$GRA_UUID" "$GRA_SEQNO"; then
        case "$GALERA_PEER_OBSERVATION" in
          primary) _join_primary; return 1 ;;
          conflict) _refuse_bootstrap "remote position ahead or UUID differs"; return 1 ;;
          *) reason="remote position or membership uncertain" ;;
        esac
      fi ;;
    *) _refuse_bootstrap "bootstrap authority revoked"; return 1 ;;
  esac

  # Only transient verification failures can retry. Restore the exact grant,
  # including an initial record, before allowing another launch attempt.
  if ! _write_pending 0; then
    _refuse_bootstrap "failed to restore bootstrap authority"
    return 1
  fi
  if [ -n "$reason" ]; then
    _refuse_bootstrap "$reason"
    return 1
  fi
  echo "grastate.dat: safe_to_bootstrap=1, $POD_NAME will bootstrap."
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

_start_galera_watcher() {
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
    SOCK=/run/mysqld/mysqld.sock
    SYNCED_ONCE=0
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
        STATE=$(mariadb "-u${MARIADB_ROOT_USER}" "-p${MARIADB_ROOT_PASSWORD}" \
          -S "${SOCK}" -N -s \
          -e "SHOW STATUS LIKE 'wsrep_local_state';" 2>/dev/null \
          | awk '{print $2}')
        CLUSTER_STATUS=$(mariadb "-u${MARIADB_ROOT_USER}" "-p${MARIADB_ROOT_PASSWORD}" \
          -S "${SOCK}" -N -s \
          -e "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null \
          | awk '{print $2}')
      fi
      if [ "${STATE}" = "4" ] && [ "${CLUSTER_STATUS}" = "Primary" ]; then
        # A failed marker refresh may still revoke, but cannot confirm cleanup.
        printf "primary" > "${DATA_DIR}/.galera-role.tmp" \
          && chown mysql:mysql "${DATA_DIR}/.galera-role.tmp" 2>/dev/null \
          && mv "${DATA_DIR}/.galera-role.tmp" "${DATA_DIR}/.galera-role" || STATE=""
        # Re-touch .galera-synced every tick (not once): the roleprobe and
        # memberJoin freshness gates reject markers older than 30s to detect a
        # dead writer, so a live-and-synced node MUST keep refreshing the
        # marker's mtime or memberJoin would wrongly report it stale and never
        # close. SYNCED_ONCE only gates the one-time "first reached Synced" log.
        touch "${DATA_DIR}/.galera-synced" || STATE=""
        chown mysql:mysql "${DATA_DIR}/.galera-synced" 2>/dev/null || true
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
      if [ "$CLUSTER_STATUS" = "Primary" ]; then
        _advance_bootstrap_pending_in_watcher "$STATE" "$CLUSTER_STATUS" \
          || echo "Galera startup: could not update the pending bootstrap record." >&2
      fi
      sleep 3
    done
  ) &
}

main() {
  trap 'exit 143' TERM
  trap 'exit 130' INT
  setup_data_dir
  _report_previous_prestop_outcome
  _clear_stale_markers_on_start || return 1
  rm -f "${DATA_DIR}/sst_in_progress" 2>/dev/null || true
  _capture_prior_graceful_shutdown_evidence || return 1

  local cluster_address
  cluster_address=$(build_cluster_address)

  # Do NOT persist wsrep_sst_auth. It is only consumed by the mariabackup/
  # xtrabackup/mysqldump SST methods; this addon uses `wsrep_sst_method = rsync`
  # (config/mariadb-galera.tpl), which does not authenticate via wsrep_sst_auth,
  # so the credential was unused. Worse, it was written to DATA_DIR — a
  # `needSnapshot: true` volume — so the plaintext root password rode into every
  # volume snapshot / backup. Remove any stale file left by a previous chart
  # version; do not recreate it.
  remove_stale_galera_sst_auth || return 1

  local wsrep_args=(
    "--wsrep-cluster-address=${cluster_address}"
    "--wsrep-cluster-name=${CLUSTER_NAME:-mariadb-galera}"
    "--wsrep-node-name=${POD_NAME}"
    "--wsrep-node-address=${POD_IP:-127.0.0.1}"
  )

  local bootstrap_mode=0
  if should_bootstrap; then
    bootstrap_mode=1
  fi

  if [ "${bootstrap_mode}" = "1" ]; then
    echo "Starting Galera cluster bootstrap (--wsrep-new-cluster)..."
    _start_galera_watcher
    _run_mariadbd "${wsrep_args[@]}" --wsrep-new-cluster
  else
    if [ -n "${GALERA_BOOTSTRAP_DEFER_REASON:-}" ]; then
      echo "Galera bootstrap deferred: ${GALERA_BOOTSTRAP_DEFER_REASON}"
      exit 1
    fi
    local pod_index="${POD_NAME##*-}"
    if [ "$pod_index" != "0" ]; then
      _wait_for_primary_peer || return 1
    fi
    echo "Joining Galera cluster at ${cluster_address}..."
    _start_galera_watcher
    _run_mariadbd "${wsrep_args[@]}"
  fi
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

main "$@"
