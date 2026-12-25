#!/bin/bash

# shellcheck disable=SC2153
# shellcheck disable=SC2207
# shellcheck disable=SC2034

# This is magic for shellspec ut framework. "test" is a `test [expression]` well known as a shell command.
# Normally test without [expression] returns false. It means that __() { :; }
# function is defined if this script runs directly.
#
# shellspec overrides the test command and returns true *once*. It means that
# __() function defined internally by shellspec is called.
#
# In other words. If not in test mode, __ is just a comment. If test mode, __
# is a interception point.
# you should set ut_mode="true" when you want to run the script in shellspec file.
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

primary=""
primary_port="6379"
redis_legacy_announce_host_value=""
redis_legacy_announce_port_value=""
redis_template_conf="/etc/conf/redis.conf"
redis_real_conf="/etc/redis/redis.conf"
redis_extra_conf="/etc/conf/extra/redis.conf"
redis_acl_file="/data/users.acl"
redis_acl_file_bak="/data/users.acl.bak"
sentinel_cli_timeout=${SENTINEL_CLI_TIMEOUT:-3}
sentinel_poll_interval=${SENTINEL_POLL_INTERVAL:-2}
sentinel_discovery_timeout=${SENTINEL_DISCOVERY_TIMEOUT:-75}
sentinel_max_attempts=${SENTINEL_MAX_ATTEMPTS:-$(( sentinel_discovery_timeout / sentinel_poll_interval + 1 ))}
sentinel_cold_recovery_polls=${SENTINEL_COLD_RECOVERY_POLLS:-3}
service_port=${SERVICE_PORT:-6379}

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

load_redis_template_conf() {
  echo "include $redis_template_conf" >> $redis_real_conf
  # if the file redis_extra_conf exists, include it too
  if [ -f $redis_extra_conf ]; then
    echo "include $redis_extra_conf" >> $redis_real_conf
  fi
}

extract_lb_host_by_svc_name() {
  local svc_name="$1"
  for lb_composed_name in $(echo "$REDIS_LB_ADVERTISED_HOST" | tr ',' '\n' ); do
    if [[ ${lb_composed_name} == *":"* ]]; then
       if [[ ${lb_composed_name%%:*} == "$svc_name" ]]; then
         echo "${lb_composed_name#*:}"
         break
       fi
    else
       break
    fi
  done
}

build_redis_default_accounts() {
  unset_xtrace_when_ut_mode_false
  if ! is_empty "$REDIS_REPL_PASSWORD"; then
    echo "masteruser $REDIS_REPL_USER" >> $redis_real_conf
    echo "masterauth $REDIS_REPL_PASSWORD" >> $redis_real_conf
    echo "user $REDIS_REPL_USER on +psync +replconf +ping >$REDIS_REPL_PASSWORD" >> $redis_acl_file
  fi
  if ! is_empty "$REDIS_SENTINEL_PASSWORD"; then
    echo "user $REDIS_SENTINEL_USER on allchannels +multi +slaveof +ping +exec +subscribe +config|rewrite +role +publish +info +client|setname +client|kill +script|kill >$REDIS_SENTINEL_PASSWORD" >> $redis_acl_file
  fi
  if ! is_empty "$REDIS_DEFAULT_PASSWORD"; then
    echo "protected-mode yes" >> $redis_real_conf
    echo "user default on >$REDIS_DEFAULT_PASSWORD ~* &* +@all " >> $redis_acl_file
  else
    echo "protected-mode no" >> $redis_real_conf
  fi
  set_xtrace_when_ut_mode_false
  echo "aclfile /data/users.acl" >> $redis_real_conf
  echo "build default accounts succeeded!"
}

build_announce_ip_and_port() {
  # build announce ip and port according to whether the announce addr is exist
  if ! is_empty "$redis_announce_host_value" && ! is_empty "$redis_announce_port_value"; then
    echo "redis use nodeport $redis_announce_host_value:$redis_announce_port_value to announce"
    {
      echo "replica-announce-port $redis_announce_port_value"
      echo "replica-announce-ip $redis_announce_host_value"
    } >> $redis_real_conf
  elif [ "$FIXED_POD_IP_ENABLED" == "true" ]; then
      echo "" > /data/.fixed_pod_ip_enabled
      echo "redis use immutable pod ip $CURRENT_POD_IP to announce"
      echo "replica-announce-ip $CURRENT_POD_IP" >> /etc/redis/redis.conf
  else
    current_pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$REDIS_POD_FQDN_LIST" "$CURRENT_POD_NAME")
    if is_empty "$current_pod_fqdn"; then
      echo "Error: Failed to get current pod: $CURRENT_POD_NAME fqdn from redis pod fqdn list: $REDIS_POD_FQDN_LIST. Exiting."
      exit 1
    fi
    echo "redis use kb pod fqdn $current_pod_fqdn to announce"
    echo "replica-announce-ip $current_pod_fqdn" >> $redis_real_conf
  fi
}

build_redis_service_port() {
  if [ "$TLS_ENABLED" == "true" ]; then
    echo "tls-port $service_port" >> $redis_real_conf
  else
    echo "port $service_port" >> $redis_real_conf
  fi
}

build_replicaof_config() {
  init_or_get_primary_from_redis_sentinel || exit 1
  ! is_empty "$primary" || exit 1
  if check_current_pod_is_primary; then
    return
  else
    echo "replicaof $primary $primary_port" >> $redis_real_conf
  fi
}

rebuild_redis_acl_file() {
  if [ -f $redis_acl_file ]; then
    sed "/user default on/d" $redis_acl_file > $redis_acl_file_bak && mv $redis_acl_file_bak $redis_acl_file
    sed "/user $REDIS_REPL_USER on/d" $redis_acl_file > $redis_acl_file_bak && mv $redis_acl_file_bak $redis_acl_file
    sed "/user $REDIS_SENTINEL_USER on/d" $redis_acl_file > $redis_acl_file_bak && mv $redis_acl_file_bak $redis_acl_file
  else
    touch $redis_acl_file
  fi
}

normalize_host() {
  local host=${1#\[}
  printf '%s\n' "${host%\]}"
}

host_equals() {
  local left right
  left=$(normalize_host "$1")
  right=$(normalize_host "$2")
  [[ ${left,,} == "${right,,}" ]]
}

# Pass only the variable name through traced calls. Never put credentials in argv.
discovery_cli() (
  { set +x; } 2>/dev/null
  local auth_var=$1 host=$2 port=$3 limit=$sentinel_cli_timeout
  local -a tls_args
  shift 3
  if [[ $ut_mode != true && -n ${deadline:-} ]]; then
    local remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || return 124
    if (( remaining < limit )); then limit=$remaining; fi
  fi
  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  if [[ -n ${!auth_var:-} ]]; then
    export REDISCLI_AUTH="${!auth_var}"
  else
    unset REDISCLI_AUTH
  fi
  timeout "$limit" redis-cli "${tls_args[@]}" --raw --no-auth-warning -h "$host" -p "$port" "$@" 2>/dev/null
)

sentinel_cli() {
  discovery_cli SENTINEL_PASSWORD "$@"
}

data_peer_cli() {
  local reply
  reply=$(discovery_cli REDIS_DEFAULT_PASSWORD "$@") || return 1
  printf '%s\n' "${reply//$'\r'/}"
}

query_sentinel_master_info() {
  local reply first record ip rest
  reply=$(sentinel_cli "$1" "$2" SENTINEL master "$3") || return 1
  reply=${reply//$'\r'/}
  first=${reply%%$'\n'*}
  if [[ $first == "ERR No such master"* ]]; then
    echo no_such_master
    return 0
  fi
  [[ ! $first =~ ^[A-Z][A-Z_]+(\ |$) ]] || return 1

  # Keep empty values in the alternating key/value stream.
  record=$(awk '
    NR % 2 == 1 { key = $0; next }
    { field[key] = $0 }
    END {
      if (NR % 2 || field["ip"] !~ /^[[:alnum:]_.:\[\]-]+$/ ||
          field["port"] !~ /^[0-9]+$/ || field["flags"] !~ /^[a-z_,]+$/ ||
          field["config-epoch"] !~ /^[0-9]+$/) exit 1
      down = field["down-after-milliseconds"]
      fail = field["failover-timeout"]
      if (down !~ /^[0-9]+$/) down = 5000
      if (fail !~ /^[0-9]+$/) fail = 60000
      printf "%s|%s|%s|%s|%s|%s", field["ip"], field["port"], field["flags"], field["config-epoch"], down, fail
    }' <<< "$reply") || return 1
  ip=$(normalize_host "${record%%|*}")
  [[ -n $ip && $ip != *'['* && $ip != *']'* ]] || return 1
  rest=${record#*|}
  echo "monitored|$ip|$rest"
}

peer_has_active_primary() {
  local peer info
  local -a peers
  IFS=',' read -ra peers <<< "${REDIS_POD_FQDN_LIST:-}"
  for peer in "${peers[@]}"; do
    [[ -z $peer || $peer == "$CURRENT_POD_NAME."* || $peer == "${POD_FQDN:-}" ]] && continue
    info=$(data_peer_cli "$peer" "$service_port" INFO replication) || continue
    if grep -qx 'role:master' <<< "$info"; then
      echo "Peer $peer still reports role:master, waiting for convergence."
      return 0
    fi
  done
  return 1
}

# Only the minimum pod itself knows its fixed IP or advertised endpoint.
points_to_default_primary() {
  local primary=$1 primary_port=$2
  if [[ $primary_port == "$service_port" ]] && host_equals "$primary" "$min_lex_pod_fqdn"; then
    return 0
  fi
  [[ -n $min_lex_pod && $CURRENT_POD_NAME == "$min_lex_pod" ]] && check_current_pod_is_primary >/dev/null
}

# Classify a complete poll. Only the highest epoch can elect a primary,
# but a failover reported at any epoch blocks the election.
poll_sentinels() {
  local sentinel record state ip port flags epoch down key
  local monitored=0 absent=0 errors=0 failover=false clean=true
  local o_down=0 s_down=0 best_votes=0 best_key=""
  local -A votes=()
  decision="wait"
  summary=""
  max_epoch=-1
  max_down_ms=0

  for sentinel in "${sentinels[@]}"; do
    if ! record=$(query_sentinel_master_info "$sentinel" "${SENTINEL_SERVICE_PORT:-26379}" "$master_name"); then
      errors=$((errors + 1))
      summary+=" $sentinel=error"
      continue
    fi
    summary+=" $sentinel=$record"
    if [[ $record == no_such_master ]]; then
      absent=$((absent + 1))
      continue
    fi
    IFS='|' read -r state ip port flags epoch down _ <<< "$record"
    monitored=$((monitored + 1))
    [[ $flags == master ]] || clean=false
    case ",$flags," in
      *,failover_in_progress,*|*,force_failover,*) failover=true ;;
    esac
    if (( 10#$down > max_down_ms )); then max_down_ms=$((10#$down)); fi
    epoch=$((10#$epoch))
    if (( epoch > max_epoch )); then
      max_epoch=$epoch
      votes=()
      best_votes=0
      o_down=0
      s_down=0
    fi
    (( epoch == max_epoch )) || continue
    [[ ,$flags, == *,o_down,* ]] && o_down=$((o_down + 1))
    [[ ,$flags, == *,s_down,* ]] && s_down=$((s_down + 1))
    key="${ip,,}|$port"
    votes[$key]=$((${votes[$key]:-0} + 1))
    if (( votes[$key] > best_votes )); then
      best_votes=${votes[$key]}
      best_key=$key
    fi
  done

  summary="monitored=$monitored absent=$absent errors=$errors max_epoch=$max_epoch$summary"
  if (( absent >= quorum && monitored == 0 )); then
    decision=initialize
  elif (( monitored > 0 && monitored < quorum && absent > 0 && monitored + absent >= quorum && max_epoch == 0 )); then
    local min_lex_pod min_lex_pod_fqdn
    min_lex_pod=$(min_lexicographical_order_pod "$REDIS_POD_NAME_LIST")
    min_lex_pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$REDIS_POD_FQDN_LIST" "$min_lex_pod")
    for key in "${!votes[@]}"; do
      points_to_default_primary "${key%|*}" "${key#*|}" || return 0
    done
    decision=partial
  elif (( best_votes >= quorum )) && [[ $failover == false ]]; then
    IFS='|' read -r primary primary_port <<< "$best_key"
    if ! check_current_pod_is_primary >/dev/null; then
      decision=replica
    elif (( ${#votes[@]} == 1 )); then
      if [[ $clean == true ]]; then
        decision=healthy
      elif (( best_votes == total_sentinels &&
             (o_down == total_sentinels ||
              ((total_sentinels == 1 || ${COMPONENT_REPLICAS:-3} <= 1) && s_down == total_sentinels)) )); then
        decision=cold
      fi
    fi
  fi
}

init_or_get_primary_from_redis_sentinel() {
  if is_empty "${SENTINEL_COMPONENT_NAME:-}"; then
    echo "SENTINEL_COMPONENT_NAME env is not set, try to use default primary node."
    get_default_initialize_primary_node
    return
  fi

  local -a sentinels
  IFS=',' read -ra sentinels <<< "${SENTINEL_POD_FQDN_LIST:-}"
  local total_sentinels=${#sentinels[@]}
  if (( total_sentinels == 0 )) || [[ ,$SENTINEL_POD_FQDN_LIST, == *,,* ]]; then
    echo "Error: Required environment variable SENTINEL_POD_FQDN_LIST is not set."
    exit 1
  fi

  local master_name="${CUSTOM_SENTINEL_MASTER_NAME:-$REDIS_COMPONENT_NAME}"
  local quorum=$((total_sentinels / 2 + 1)) start_sec=$SECONDS
  local deadline=$((start_sec + sentinel_discovery_timeout)) attempt=0
  # poll_sentinels sets these per-round results in the caller.
  local decision summary max_epoch max_down_ms
  local pre_sdown_wait required_polls
  local view previous="" stable_polls=0 first_seen=0 ready

  while (( attempt < sentinel_max_attempts )); do
    attempt=$((attempt + 1))
    poll_sentinels
    [[ $ut_mode == true ]] || (( SECONDS < deadline )) || break
    case "$decision" in
      initialize)
        echo "Sentinel majority reports no registered master."
        get_default_initialize_primary_node
        return ;;
      replica)
        echo "Sentinel majority selected $primary port $primary_port epoch $max_epoch."
        return 0 ;;
    esac

    # A change of path, epoch or endpoint invalidates every prior confirmation.
    view="$decision|$max_epoch|$primary|$primary_port"
    if [[ $view != "$previous" ]]; then
      stable_polls=0
      first_seen=$SECONDS
      previous=$view
    fi
    stable_polls=$((stable_polls + 1))
    pre_sdown_wait=$(((max_down_ms + 999) / 1000 + 2))
    if (( pre_sdown_wait < 7 )); then pre_sdown_wait=7; fi
    if (( pre_sdown_wait > 15 )); then pre_sdown_wait=15; fi
    ready=false
    case "$decision" in
      partial)
        (( stable_polls >= 3 )) && ready=true ;;
      healthy)
        if [[ $ut_mode == true ]]; then
          required_polls=${SENTINEL_SELF_CONFIRM_POLLS:-$(((pre_sdown_wait + sentinel_poll_interval - 1) / sentinel_poll_interval + 1))}
          (( stable_polls >= required_polls )) && ready=true
        elif (( stable_polls >= 2 && SECONDS - first_seen >= pre_sdown_wait )); then
          ready=true
        fi ;;
      cold)
        if (( stable_polls >= sentinel_cold_recovery_polls )) &&
           { [[ $ut_mode == true ]] || (( SECONDS - start_sec >= pre_sdown_wait )); }; then
          ready=true
        fi ;;
    esac
    if [[ $ready == true ]]; then
      if peer_has_active_primary; then
        previous=""
      else
        [[ $ut_mode == true ]] || (( SECONDS < deadline )) || break
        if [[ $decision == partial ]]; then
          echo "Resuming partial Sentinel registration."
          get_default_initialize_primary_node
        else
          echo "Confirmed $decision primary $primary port $primary_port epoch $max_epoch."
        fi
        return 0
      fi
    fi

    (( attempt < sentinel_max_attempts )) || break
    if [[ $ut_mode != true ]] && (( SECONDS + sentinel_poll_interval >= deadline )); then break; fi
    sleep_when_ut_mode_false "$sentinel_poll_interval"
  done
  echo "Error: Sentinel discovery failed attempts=$attempt quorum=$quorum $summary"
  exit 1
}

get_default_initialize_primary_node() {
  # TODO: if has advertise svc and port, we should use it as default primary node info instead of the fqdn
  min_lex_pod=$(min_lexicographical_order_pod "$REDIS_POD_NAME_LIST")
  min_lex_pod_fqdn=$(get_target_pod_fqdn_from_pod_fqdn_vars "$REDIS_POD_FQDN_LIST" "$min_lex_pod")
  if is_empty "$min_lex_pod_fqdn"; then
    echo "Error: Failed to get min lexicographical order pod: $CURRENT_POD_NAME fqdn from redis pod fqdn list: $REDIS_POD_FQDN_LIST. Exiting."
    exit 1
  fi
  echo "get the minimum lexicographical order pod name: $min_lex_pod_fqdn as default primary node"
  primary="$min_lex_pod_fqdn"
  primary_port=$service_port
}

check_current_pod_is_primary() {
  local current_pod_fqdn_prefix="${CURRENT_POD_NAME,,}.${REDIS_COMPONENT_NAME,,}"
  local host
  host=$(normalize_host "$primary")
  if ! is_empty "$CURRENT_POD_NAME" && ! is_empty "$REDIS_COMPONENT_NAME" &&
     [[ ${host,,} == "$current_pod_fqdn_prefix" || ${host,,} == "$current_pod_fqdn_prefix."* ||
        ${host,,} == "$current_pod_fqdn_prefix-headless" || ${host,,} == "$current_pod_fqdn_prefix-headless."* ]]; then
    echo "current pod is primary with name mapping, primary node: $primary, pod fqdn prefix:$current_pod_fqdn_prefix"
    return 0
  fi

  if ! is_empty "$redis_announce_host_value" && ! is_empty "$redis_announce_port_value"; then
    if host_equals "$primary" "$redis_announce_host_value" && equals "$primary_port" "$redis_announce_port_value"; then
      echo "current pod is primary with advertised svc mapping, primary: $primary, primary port: $primary_port, advertised ip:$redis_announce_host_value, advertised port:$redis_announce_port_value"
      return 0
    fi
    echo "redis advertised svc host and port exist but not match, primary: $primary, primary port: $primary_port, advertised ip:$redis_announce_host_value, advertised port:$redis_announce_port_value"
  fi

  if ! is_empty "$redis_legacy_announce_host_value" && ! is_empty "$redis_legacy_announce_port_value" &&
     host_equals "$primary" "$redis_legacy_announce_host_value" && equals "$primary_port" "$redis_legacy_announce_port_value"; then
    echo "current pod is primary with legacy IPv6 LB registration, primary: $primary, primary port: $primary_port"
    return 0
  fi

  if ! is_empty "$CURRENT_POD_IP" && host_equals "$primary" "$CURRENT_POD_IP" && equals "$primary_port" "$service_port"; then
    echo "current pod is primary with pod ip mapping, primary node: $primary, pod ip:$CURRENT_POD_IP, service port:$service_port"
    return 0
  fi
  return 1
}

start_redis_server() {
    module_path="/var/lib/falkordb/bin"
    exec_cmd="exec redis-server /etc/redis/redis.conf"
    if [ -f ${module_path}/falkordb.so ]; then
        exec_cmd="$exec_cmd --loadmodule ${module_path}/falkordb.so ${FALKORDB_ARGS}"
    fi
    echo "Starting falkordb server cmd: $exec_cmd"
    eval "$exec_cmd"
}

is_unique_advertised_port() {
  local entry matches=0
  for entry in "${advertised_ports[@]}"; do
    if [[ ${entry##*:} == "$1" ]]; then
      matches=$((matches + 1))
    fi
  done
  (( matches == 1 ))
}

# TODO: if instanceTemplate is specified, the pod service could not be parsed from the pod ordinal.
parse_redis_announce_addr() {
  redis_legacy_announce_host_value=""
  redis_legacy_announce_port_value=""
  if is_empty "$REDIS_ADVERTISED_PORT"; then
     REDIS_ADVERTISED_PORT="$REDIS_LB_ADVERTISED_PORT"
  fi
  # try to get the announce ip and port from REDIS_ADVERTISED_PORT(support NodePort currently) first
  if is_empty "${REDIS_ADVERTISED_PORT}"; then
    echo "Environment variable REDIS_ADVERTISED_PORT not found. Ignoring."
    # if redis is in host network mode, use the host ip and port as the announce ip and port
    if ! is_empty "${REDIS_HOST_NETWORK_PORT}"; then
      echo "redis is in host network mode, use the host ip:$CURRENT_POD_HOST_IP and port:$REDIS_HOST_NETWORK_PORT as the announce ip and port."
      redis_announce_port_value="$REDIS_HOST_NETWORK_PORT"
      redis_announce_host_value="$CURRENT_POD_HOST_IP"
    fi
    return 0
  fi

  local pod_name="$1"
  local found=false
  pod_name_ordinal=$(extract_obj_ordinal "$pod_name")
  # the value format of REDIS_ADVERTISED_PORT is "pod1Svc:advertisedPort1,pod2Svc:advertisedPort2,..."
  advertised_ports=($(split "$REDIS_ADVERTISED_PORT" ","))
  for advertised_port in "${advertised_ports[@]}"; do
    parts=($(split "$advertised_port" ":"))
    local svc_name="${parts[0]}"
    local port="${parts[1]}"
    svc_name_ordinal=$(extract_obj_ordinal "$svc_name")
    if [[ "$svc_name_ordinal" == "$pod_name_ordinal" ]]; then
      echo "Found matching svcName and port for podName '$pod_name', REDIS_ADVERTISED_PORT: $REDIS_ADVERTISED_PORT. svcName: $svc_name, port: $port."
      redis_announce_port_value="$port"
      lb_host=$(extract_lb_host_by_svc_name "$svc_name")
      if [ -n "$lb_host" ]; then
        echo "Found load balancer host for svcName '$svc_name', value is '$lb_host'."
        redis_announce_host_value="$lb_host"
        redis_announce_port_value="6379"
        # postProvision splits IPv6 LB entries at the last colon and registers
        # the host IP instead. Only the initial primary can claim a shared port.
        if [[ $lb_host == *:* ]] && ! is_empty "$CURRENT_POD_HOST_IP" && ! is_empty "$port" &&
           { is_unique_advertised_port "$port" || is_empty "${REDIS_POD_NAME_LIST:-}" ||
             [[ $pod_name == "$(min_lexicographical_order_pod "$REDIS_POD_NAME_LIST")" ]]; }; then
          redis_legacy_announce_host_value="$CURRENT_POD_HOST_IP"
          redis_legacy_announce_port_value="$port"
        fi
      else
        redis_announce_host_value="$CURRENT_POD_HOST_IP"
      fi
      found=true
      break
    fi
  done

  if equals "$found" false; then
    echo "Error: No matching svcName and port found for podName '$pod_name', REDIS_ADVERTISED_PORT: $REDIS_ADVERTISED_PORT. Exiting."
    exit 1
  fi
}

# build redis.conf
build_redis_conf() {
  load_redis_template_conf
  build_announce_ip_and_port
  build_redis_service_port
  build_replicaof_config
  rebuild_redis_acl_file
  build_redis_default_accounts
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
load_common_library
parse_redis_announce_addr "$CURRENT_POD_NAME"
build_redis_conf
start_redis_server
