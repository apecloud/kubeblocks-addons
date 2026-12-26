#!/bin/bash
# The controller preserves the current role on failure. A zero-slot master
# must never evict the exclusive primary label from the actual slot owner.
probe_unknown() {
  printf 'action=roleProbe phase=%s retry_safe=yes detail=%s\n' "$1" "$2" >&2
  return 1
}

valid_epoch() {
  local LC_ALL=C value="$1" limit=18446744073709551616
  case "$value" in ''|*[!0-9]*) return 1 ;; esac
  # Bash arithmetic is signed. Compare equal-width decimal strings instead.
  while [[ "$value" == 0?* ]]; do value="${value#0}"; done
  # shellcheck disable=SC2071
  [[ ${#value} -lt 20 || ( ${#value} -eq 20 && "$value" < "$limit" ) ]]
}

owns_slots() {
  local token first last
  for token in "$@"; do
    # Migrating and importing markers are not ownership claims.
    [[ "$token" =~ ^[0-9]{1,5}(-[0-9]{1,5})?$ ]] || continue
    first=${token%-*}
    last=${token#*-}
    if (( 10#$first <= 10#$last && 10#$last <= 16383 )); then return 0; fi
  done
  return 1
}

probe_cli() {
  set +x
  [ -n "${VALKEY_DEFAULT_PASSWORD:-}" ] || return 1
  VALKEYCLI_AUTH="$VALKEY_DEFAULT_PASSWORD" valkey-cli --raw --no-auth-warning \
    -h 127.0.0.1 -p "${KB_SERVICE_PORT:-$SERVICE_PORT}" "$@" 2>/dev/null
}

# CLUSTER NODES uses ip:port@bus,hostname[,aux] or a named endpoint.
probe_hostname() {
  local value
  if [[ "$1" == *,* ]]; then
    value=${1#*,}
    value=${value%%,*}
  else
    value=${1%%:*}
  fi
  printf -v "$2" '%s' "$value"
}

valid_probe_fqdn() {
  local LC_ALL=C label='[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?'
  local fqdn="^$label([.]$label)+$"
  [[ ${#1} -le 253 && ! $1 =~ ^[0-9.]+$ && $1 =~ $fqdn ]]
}

# The pod's environment can predate a scale-out. A new ordinal must
# match both the pod name stem and the entire headless Service domain.
check_parent_shard() {
  local host=$1 self=$2 member pod known
  local members=()
  if ! valid_probe_fqdn "$host"; then
    probe_unknown parent 'cannot confirm parent hostname'
    return 1
  fi
  IFS=, read -r -a members <<< "${CURRENT_SHARD_POD_FQDN_LIST:-}"
  for member in "${members[@]}"; do
    if [[ "$host" == "$member" ]]; then return 0; fi
  done

  member=${members[0]:-$self}
  known=${member%%.*}
  pod=${host%%.*}
  if ! valid_probe_fqdn "$member" || [[ ! "$known" =~ ^.+-[0-9]+$ ]]; then
    probe_unknown parent 'cannot confirm local shard identity'
    return 1
  fi
  if [[ "$pod" =~ ^.+-[0-9]+$ && "${pod%-*}" == "${known%-*}" &&
        "${host#*.}" == "${member#*.}" ]]; then
    return 0
  fi
  probe_unknown cross-shard 'parent is outside the local shard'
}

probe_cluster_role() {
  local snapshot line parent="" role="" epoch="" found=0
  local fields=() host self=""
  # A single CLI capture and Bash builtins keep probe timeouts from
  # orphaning pipeline children under kbagent.
  snapshot=$(probe_cli CLUSTER NODES) || {
    probe_unknown query 'CLUSTER NODES unavailable'
    return 1
  }
  while IFS= read -r line; do
    read -r -a fields <<< "${line%$'\r'}"
    [[ ",${fields[2]}," == *,myself,* ]] || continue
    if [[ -n "$role" || ${#fields[@]} -lt 8 || "${fields[7]}" != connected ||
          ( ",${fields[2]}," == *,master,* && ",${fields[2]}," == *,slave,* ) ]]; then
      probe_unknown identity 'invalid or ambiguous myself row'
      return 1
    fi
    case ",${fields[2]}," in
      *,handshake,*|*,noaddr,*|*,fail,*) break ;;
      *,master,*)
        if [[ "${fields[3]}" != - ]] || ! owns_slots "${fields[@]:8}"; then
          probe_unknown slots 'local master has no confirmed slots'
          return 1
        fi
        role=primary
        epoch=${fields[6]} ;;
      *,slave,*)
        role=secondary
        parent=${fields[3]}
        probe_hostname "${fields[1]}" self ;;
      *) probe_unknown role 'unrecognized local flags'; return 1 ;;
    esac
  done <<< "$snapshot"

  if [[ "$role" == secondary ]]; then
    # A failed parent can still own slots while failover is in progress.
    # Its epoch, not the replica's local epoch, versions this binding.
    while IFS= read -r line; do
      read -r -a fields <<< "${line%$'\r'}"
      [[ "${fields[0]}" == "$parent" ]] || continue
      found=$((found+1))
      case ",${fields[2]}," in
        *,handshake,*|*,noaddr,*|*,slave,*)
          probe_unknown parent 'unusable parent identity'
          return 1 ;;
        *,master,*)
          probe_hostname "${fields[1]}" host
          check_parent_shard "$host" "$self" || return 1
          if owns_slots "${fields[@]:8}"; then epoch=${fields[6]}; fi ;;
      esac
    done <<< "$snapshot"
    if [[ "$found" != 1 || "$parent" == - ]]; then
      probe_unknown parent 'missing or ambiguous parent'
      return 1
    fi
  fi
  if [[ -z "$role" ]] || ! valid_epoch "$epoch"; then
    probe_unknown role 'no authoritative slot owner and epoch'
    return 1
  fi
  printf '%s %s' "$role" "$epoch"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  probe_cluster_role
fi
