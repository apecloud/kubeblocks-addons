#!/bin/bash
# Keep the shared credential out of execution traces.
set +x
# Every shard starts independently. postProvision forms the group once
# all configured pods answer, including pods which are not yet Ready.
start_error() {
  printf 'action=server-start phase=%s retry_safe=no detail=%s\n' "$1" "$2" >&2
  return 1
}

validate_port_range() {
  if ! [[ "$2" =~ ^[1-9][0-9]{0,4}$ ]] || [ "$2" -gt 65535 ]; then
    start_error env "$1 must be an integer in 1..65535"
    return 1
  fi
}

validate_required_env() {
  local name missing="" physical
  for name in CURRENT_POD_NAME CURRENT_POD_IP CURRENT_SHARD_POD_FQDN_LIST \
    SERVICE_PORT VALKEY_DATA_DIR VALKEY_DEFAULT_PASSWORD; do
    if [ -z "${!name}" ]; then missing="$missing $name"; fi
  done
  if [ -n "$missing" ]; then
    start_error env "missing required variables:$missing, refusing to start"
    return 1
  fi
  if [ "$VALKEY_DATA_DIR" = / ]; then
    start_error env "VALKEY_DATA_DIR must not be the filesystem root"
    return 1
  fi
  physical=$(cd -P "$VALKEY_DATA_DIR" 2>/dev/null && pwd -P)
  if [ "$physical" != "$VALKEY_DATA_DIR" ]; then
    start_error env "VALKEY_DATA_DIR must be an existing canonical path"
    return 1
  fi
  validate_port_range SERVICE_PORT "$SERVICE_PORT" || return 1
  validate_port_range CLUSTER_BUS_PORT "${CLUSTER_BUS_PORT:-$((SERVICE_PORT+10000))}"
}

resolve_self_fqdn() {
  local fqdn list=()
  IFS=, read -r -a list <<< "$CURRENT_SHARD_POD_FQDN_LIST"
  for fqdn in "${list[@]}"; do
    if [ "${fqdn%%.*}" = "$CURRENT_POD_NAME" ]; then
      echo "$fqdn"
      return 0
    fi
  done
  start_error announce "$CURRENT_POD_NAME not found in CURRENT_SHARD_POD_FQDN_LIST"
}

# ACLs are local to each engine. Refresh the one init account from the
# shared Secret on every start, including restarts and new replicas.
build_acl_file() {
  local file=$1 tmp digest
  digest=$(printf %s "$VALKEY_DEFAULT_PASSWORD" | sha256sum) || return 1
  tmp=$(mktemp "$file.tmp.XXXXXX") || return 1
  if ! printf 'user default on #%s ~* &* +@all\n' "${digest%% *}" > "$tmp" ||
     ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
}

build_cluster_conf() {
  local hostname=$1 dir="${VALKEY_CONF_DIR:-/etc/valkey}"
  local acl="${VALKEY_ACL_FILE:-$VALKEY_DATA_DIR/users.acl}"
  umask 077
  mkdir -p "$dir" || return 1
  build_acl_file "$acl" || return 1
  cat > "$dir/valkey.conf" <<EOF || return 1
include /etc/conf/valkey.conf
dir "$VALKEY_DATA_DIR"
cluster-config-file "$VALKEY_DATA_DIR/nodes.conf"
logfile "$VALKEY_DATA_DIR/running.log"
port $SERVICE_PORT
cluster-port ${CLUSTER_BUS_PORT:-$((SERVICE_PORT+10000))}
cluster-announce-ip $CURRENT_POD_IP
cluster-announce-hostname $hostname
cluster-preferred-endpoint-type hostname
aclfile "$acl"
masteruser default
masterauth $VALKEY_DEFAULT_PASSWORD
EOF
  printf '%s\n' "$dir/valkey.conf"
}

# Keep the recorded address if DNS still lists it. Otherwise take the
# first answer in this Pod's address family.
resolve_peer_ip() {
  local addresses ip first=""
  addresses=$(getent ahosts "$1" 2>/dev/null) || return 1
  while read -r ip _; do
    [ -n "$ip" ] || continue
    if [ "$ip" = "$2" ]; then echo "$ip"; return 0; fi
    if [[ -z "$first" && ( ( "$CURRENT_POD_IP" == *:* && "$ip" == *:* ) ||
                           ( "$CURRENT_POD_IP" != *:* && "$ip" != *:* ) ) ]]; then
      first=$ip
    fi
  done <<< "$addresses"
  [ -n "$first" ] && echo "$first"
}

# parse_view validates a whole snapshot but drops IPs. Keep named noaddr
# peers (even :0@0), and leave handshakes to the engine.
named_peers() {
  local raw
  raw=$(command_on 127.0.0.1 CLUSTER NODES) || return 1
  parse_view "$raw" >/dev/null || return 1
  awk '
    $3 !~ /(^|,)(myself|handshake)(,|$)/ {
      split($2, addr, ",")
      sub(/:[0-9]+@.*/, "", addr[1])
      if (addr[2] != "") print $1, addr[2], addr[1]
    }' <<< "$raw"
}

refresh_peer_addresses() {
  # shellcheck disable=SC2034
  local action=server-start
  local pong deadline peers id host recorded ip actual fresh confirmed info
  # NODES is available during loading, before MEET is accepted.
  until pong=$(command_on 127.0.0.1 PING) && [[ "${pong%$'\r'}" == PONG ]]; do sleep 1; done
  deadline=$((SECONDS + ${ADDRESS_REFRESH_BUDGET:-300}))
  while (( SECONDS < deadline )); do
    if peers=$(named_peers); then
      [ -n "$peers" ] || return 0
      confirmed=1
      while read -r id host recorded; do
        (( SECONDS < deadline )) || break 2
        # Even an unchanged DNS answer can point at a reused IP.
        if ! ip=$(resolve_peer_ip "$host" "$recorded") || ! actual=$(command_on "$ip" CLUSTER MYID) ||
           [[ "${actual%$'\r'}" != "$id" ]]; then
          confirmed=0
          continue
        fi
        [ "$ip" != "$recorded" ] || continue
        confirmed=0
        # FORGET or RESET may have removed this peer during the lookup.
        if fresh=$(named_peers) && awk -v id="$id" '$1==id {found=1} END {exit !found}' <<< "$fresh"; then
          (( SECONDS < deadline )) || break 2
          command_on 127.0.0.1 CLUSTER MEET "$ip" "$SERVICE_PORT" "${CLUSTER_BUS_PORT:-$((SERVICE_PORT+10000))}" >/dev/null || true
        fi
      done <<< "$peers"
      if (( confirmed )) && info=$(cluster_info 127.0.0.1) && [[ "$info" == "ok "* ]]; then return 0; fi
    fi
    (( SECONDS < deadline )) || break
    sleep 2
  done
  classify address-refresh yes "peer addresses not confirmed before deadline"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  validate_required_env || exit 1
  self_fqdn=$(resolve_self_fqdn) || exit 1
  conf_file=$(build_cluster_conf "$self_fqdn") || {
    start_error config 'failed to write ACL or configuration'
    exit 1
  }
  (
    # shellcheck source=/dev/null
    source /scripts/roster.sh && refresh_peer_addresses
  ) &
  exec valkey-server "$conf_file"
fi
