#!/bin/bash

_now_ms() {
  local stamp="${EPOCHREALTIME:-}"
  if [[ $stamp =~ ^([0-9]+)[.,]([0-9]{3}) ]]; then
    printf '%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    stamp=$(date +%s%N 2>/dev/null) || return 1
    [[ $stamp =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$((stamp / 1000000))"
  fi
}

_positive_or_default() {
  if [[ $1 =~ ^[1-9][0-9]*$ ]] && [ "$1" -gt 0 ] 2>/dev/null; then
    echo "$1"
  else
    echo "$2"
  fi
}

_read_view() {
  local rows key value cluster="" members="" position="" sync=""
  rows=$(timeout "$1" mariadb -u"$MARIADB_ROOT_USER" -p"$MARIADB_ROOT_PASSWORD" \
    -S "${GALERA_PRESTOP_SOCKET:-/run/mysqld/mysqld.sock}" -N -s \
    -e "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_status','wsrep_cluster_size','wsrep_local_index','wsrep_local_state')" 2>/dev/null) || return 1
  while read -r key value; do
    case "$key" in
      wsrep_cluster_status) cluster=$value ;;
      wsrep_cluster_size)   members=$value ;;
      wsrep_local_index)    position=$value ;;
      wsrep_local_state)    sync=$value ;;
    esac
  done <<< "$rows"
  # Only publish a complete view. Partial reads must not reuse earlier fields.
  [[ -n $cluster && $members =~ ^[0-9]+$ && $position =~ ^[0-9]+$ && $sync =~ ^[0-9]+$ ]] || return 1
  status=$cluster size=$((10#$members)) index=$position state=$sync
}

main() {
  local started now waited=0
  started=$(_now_ms) || started=""
  touch "${DATA_DIR:-/var/lib/mysql}/.galera-shutting-down" 2>/dev/null || true

  local first max_wait limit poll remaining delay initial_size="" failures=0
  local status=unknown size=unknown index=unknown state=unknown outcome=unreadable line
  first=$(_positive_or_default "${GALERA_PRESTOP_FIRST_SHRINK_SECONDS:-}" 15)
  max_wait=$(_positive_or_default "${GALERA_PRESTOP_MAX_WAIT_SECONDS:-}" 45)
  limit=$(_positive_or_default "${GALERA_PRESTOP_READ_FAILURE_LIMIT:-}" 3)
  poll=$(_positive_or_default "${GALERA_PRESTOP_POLL_SECONDS:-}" 1)
  if (( first > max_wait )); then first=$max_wait; fi

  # Both deadlines include the first probe and any retries.
  local first_deadline=$((started + first * 1000)) max_deadline=$((started + max_wait * 1000))
  local deadline=$first_deadline
  while [[ -n $started ]]; do
    now=$(_now_ms) || break
    remaining=$((deadline - now))
    (( remaining >= 1000 )) || break
    if _read_view "$((remaining < 3000 ? remaining / 1000 : 3))"; then
      failures=0
      if [[ $status != Primary ]]; then outcome=not-primary; break; fi
      # Elect once. The first member of the live view must be Synced or a Donor.
      if [[ -z $initial_size ]]; then
        if [[ $index != 0 ]]; then outcome=not-waiter; break; fi
        if [[ $state != 4 && $state != 2 ]]; then outcome=not-synced; break; fi
        initial_size=$size
        outcome=no-peer-leaving
      fi
      if (( size <= 1 )); then outcome=last-member; break; fi
    else
      failures=$((failures + 1))
      if (( failures >= limit )); then outcome=unreadable; break; fi
    fi

    # A probe started in time can still finish too late to extend the wait.
    now=$(_now_ms) || break
    if (( failures == 0 && now < first_deadline && size < initial_size )); then
      deadline=$max_deadline
      outcome=timeout
    fi
    remaining=$((deadline - now))
    # If another probe cannot fit, there is no reason to sleep.
    (( remaining >= 1000 )) || break
    if (( remaining > poll * 1000 )); then remaining=$((poll * 1000)); fi
    printf -v delay '%d.%03d' "$((remaining / 1000))" "$((remaining % 1000))"
    sleep "$delay" || break
  done

  if [[ -n $started ]] && now=$(_now_ms); then waited=$(((now - started) / 1000)); fi
  line="galera-prestop outcome=$outcome waited=$waited size=$size index=$index status=$status state=$state"
  { printf '%s\n' "$line" >> "${GALERA_PRESTOP_LOG_PATH:-/proc/1/fd/1}"; } 2>/dev/null ||
    printf '%s\n' "$line" >&2 2>/dev/null || true
  mysqladmin -u"$MARIADB_ROOT_USER" -p"$MARIADB_ROOT_PASSWORD" -h127.0.0.1 shutdown 2>/dev/null || true
  return 0
}

${__SOURCED__:+false} : || return 0
main "$@" || true
exit 0
