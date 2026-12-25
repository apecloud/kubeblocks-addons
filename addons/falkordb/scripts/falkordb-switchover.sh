#!/bin/bash

# This is magic for shellspec ut framework. "test" is a `test [expression]` well known as a shell command.
# Normally test without [expression] returns false. It means that __() { :; }
# function is defined if this script runs directly.
#
# shellspec overrides the test command and returns true *once*. It means that
# __() function defined internally by shellspec is called.
#
# In other words. If not in test mode, __ is just a comment. If test mode, __
# is a interception point.
#
# you should set ut_mode="true" when you want to run the script in shellspec file.
#
# shellcheck disable=SC2034
# shellcheck disable=SC2153
ut_mode="false"
test || __() { :; }

redis_service_port=${SERVICE_PORT:-6379}
work_budget=45
sync_budget=30
restore_deadline=55
cli_timeout=${cli_timeout:-3}
poll_interval=1
failover_retry_attempts=3
failover_retry_interval=5
max_info_refresh_ms=20000
max_ping_reply_ms=2000

# The EXIT trap may run after the candidate function has returned.
script_start=
phase_deadline=
declare -A ORIGINAL_PRIORITIES RUN_IDS EXPECTED_PRIORITIES PENDING_RESTORE
RESTORE_ATTEMPTED=false
CANDIDATE_POD=
SYNCED_SENTINEL=
VIEW_MISMATCH=

budget_now() {
  echo "$SECONDS"
}

check_budget() {
  local cost=${1:-$cli_timeout}
  [[ -z $phase_deadline ]] || (( $(budget_now) + cost <= phase_deadline ))
}

# Only sleep if the next call will still fit.
poll_sleep() {
  check_budget "$((poll_interval + cli_timeout))" || return 1
  sleep_when_ut_mode_false "$poll_interval"
}

# Pass the variable name, never its value, through traced function calls.
data_cli() {
  bounded_cli REDIS_DEFAULT_PASSWORD "$@"
}

sent_cli() {
  bounded_cli SENTINEL_PASSWORD "$@"
}

bounded_cli() {
  local auth_var=$1 host=$2 port=$3 reply first rc=0
  local -a tls_args
  shift 3
  check_budget || return 3
  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  set -- redis-cli "${tls_args[@]}" --raw --no-auth-warning -h "$host" -p "$port" "$@"
  reply=$(
    { set +x; } 2>/dev/null
    if [[ -n ${!auth_var:-} ]]; then
      REDISCLI_AUTH="${!auth_var}" timeout "$cli_timeout" "$@"
    else
      unset REDISCLI_AUTH
      timeout "$cli_timeout" "$@"
    fi
  ) || rc=$?
  case $rc in
    0) ;;
    124|137|143) return 124 ;;
    *) return 1 ;;
  esac

  # redis-cli can exit successfully even for a RESP error.
  reply=${reply//$'\r'/}
  first=${reply%%$'\n'*}
  if [[ $first != OK && $first =~ ^[A-Z][A-Z_]+(\ |$) ]]; then
    printf '%s\n' "$reply"
    return 2
  fi
  [[ -z $reply ]] || printf '%s\n' "$reply"
}

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

check_environment_exist() {
  local required_vars=(
    "SENTINEL_POD_FQDN_LIST"
    "REDIS_POD_FQDN_LIST"
    "REDIS_COMPONENT_NAME"
  )

  if [[ ${COMPONENT_REPLICAS} -lt 2 ]]; then
    exit 0
  fi

  for var in "${required_vars[@]}"; do
    if is_empty "${!var}"; then
      echo "Error: Required environment variable $var is not set." >&2
      return 1
    fi
  done

  if [ "$KB_SWITCHOVER_ROLE" != "primary" ]; then
    echo "switchover not triggered for primary, nothing to do, exit 0."
    exit 0
  fi
}

check_redis_role() {
  local host=$1 port=${2:-${SERVICE_PORT:-$redis_service_port}} role_info
  local rc=0
  role_info=$(data_cli "$host" "$port" INFO replication) || rc=$?
  (( rc != 3 )) || return 3
  if (( rc != 0 )); then
    echo "Failed to get role info from $host" >&2
    return 1
  fi

  if grep -q "^role:master$" <<< "$role_info"; then
    echo "primary"
  elif grep -q "^role:slave$" <<< "$role_info"; then
    echo "secondary"
  else
    echo "unknown"
    return 1
  fi
}

check_redis_kernel_status() {
  local role redis_pod_fqdn
  local current_master=""
  local -a redis_pod_fqdn_list
  IFS=',' read -ra redis_pod_fqdn_list <<< "${REDIS_POD_FQDN_LIST}"
  for redis_pod_fqdn in "${redis_pod_fqdn_list[@]}"; do
    role=$(check_redis_role "$redis_pod_fqdn" "$redis_service_port") || continue
    if [[ "$role" == "primary" ]]; then
      if [[ -n "$current_master" ]]; then
        echo "Error: Multiple primaries detected" >&2
        return 1
      fi
      current_master="$redis_pod_fqdn"
    fi
  done

  if [[ -z "$current_master" ]]; then
    echo "Error: No primary found" >&2
    return 1
  fi

  echo "$current_master"
  return 0
}

parse_sentinel_master() {
  awk '
    function field(value) { return value == "" ? "-" : value }
    NR % 2 { key = $0; next }
    key == "name" { found = 1 }
    key == "ip" { ip = $0 }
    key == "port" { port = $0 }
    key == "flags" { flags = $0 }
    key == "config-epoch" { epoch = $0 }
    END {
      if (found && NR % 2 == 0)
        printf "%s\t%s\t%s\t%s\n", field(ip), field(port), field(flags), field(epoch)
    }
  '
}

sentinel_failover() {
  local reply rc=0
  reply=$(sent_cli "$1" "$SENTINEL_SERVICE_PORT" SENTINEL FAILOVER "$2") || rc=$?
  case $rc in
    0) if [[ $reply == OK ]]; then return 0; fi ;;
    2) if [[ $reply == INPROG || $reply == "INPROG "* ]]; then return 2; fi ;;
    1|3|124) return "$rc" ;;
    *) return 1 ;;
  esac
  return 4
}

# A lost reply does not mean FAILOVER was rejected. Observe it without resending.
verify_unknown_failover() {
  local master_name=$1 target_sentinel=$2 initial_master=$3
  local reply rc flags pod role new_primary
  local -a pods
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  while check_budget; do
    rc=0
    reply=$(sent_cli "$target_sentinel" "$SENTINEL_SERVICE_PORT" SENTINEL MASTER "$master_name") || rc=$?
    (( rc != 3 )) || break
    if (( rc == 0 )); then
      IFS=$'\t' read -r _ _ flags _ <<< "$(parse_sentinel_master <<< "$reply")"
      if [[ ,$flags, == *,failover_in_progress,* ]]; then
        echo "Confirmed failover in progress on $target_sentinel"
        return 0
      fi
    fi

    # A previously unreachable primary can reappear before the cluster converges.
    if [[ -n $initial_master ]]; then
      check_budget || break
      rc=0
      role=$(check_redis_role "$initial_master" "$redis_service_port") || rc=$?
      (( rc != 3 )) || break
      if (( rc == 0 )) && [[ $role == secondary ]]; then
        new_primary=
        for pod in "${pods[@]}"; do
          [[ $pod != "$initial_master" ]] || continue
          check_budget || break 2
          rc=0
          role=$(check_redis_role "$pod" "$redis_service_port") || rc=$?
          (( rc != 3 )) || break 2
          if (( rc == 0 )) && [[ $role == primary ]]; then
            if [[ -n $new_primary ]]; then
              new_primary=
              break
            fi
            new_primary=$pod
          fi
        done
        if [[ -n $new_primary ]]; then
          echo "Confirmed new primary $new_primary"
          return 0
        fi
      fi
    fi
    poll_sleep || break
  done
  echo "Sentinel failover outcome unknown on $target_sentinel; could not confirm failover or primary change" >&2
  return 1
}

execute_sentinel_failover() {
  local master_name=${1:-$REDIS_COMPONENT_NAME} initial_master=${2:-}
  local attempt sentinel reply rc ip port flags epoch
  local -a sentinels
  IFS=, read -ra sentinels <<< "$SENTINEL_POD_FQDN_LIST"
  for (( attempt = 1; attempt <= failover_retry_attempts; attempt++ )); do
    for sentinel in "${sentinels[@]}"; do
      if ! check_budget "$((cli_timeout * 2))"; then
        echo "Sentinel failover budget exhausted" >&2
        return 1
      fi
      rc=0
      reply=$(sent_cli "$sentinel" "$SENTINEL_SERVICE_PORT" SENTINEL MASTER "$master_name") || rc=$?
      if (( rc == 3 )); then
        echo "Sentinel failover budget exhausted" >&2
        return 1
      fi
      (( rc == 0 )) || continue
      IFS=$'\t' read -r ip port flags epoch <<< "$(parse_sentinel_master <<< "$reply")"
      [[ $ip != - && $port != - && $flags != - && $epoch =~ ^[0-9]+$ ]] || continue
      if [[ ,$flags, == *,failover_in_progress,* ]]; then
        echo "Sentinel failover already in progress on $sentinel" >&2
        return 1
      fi

      # Reserve one verification call in case the command times out.
      if ! check_budget "$((cli_timeout * 2))"; then
        echo "Sentinel failover budget exhausted" >&2
        return 1
      fi
      rc=0
      sentinel_failover "$sentinel" "$master_name" || rc=$?
      case $rc in
        0)
          echo "Sentinel failover started with $sentinel"
          return 0 ;;
        2)
          echo "Sentinel failover already in progress on $sentinel" >&2
          return 1 ;;
        3)
          echo "Sentinel failover budget exhausted" >&2
          return 1 ;;
        1|124)
          if (( rc == 1 )); then
            echo "Sentinel failover connection failed on $sentinel; verifying failover state and primary" >&2
          else
            echo "Sentinel failover timed out on $sentinel; verifying failover state and primary" >&2
          fi
          verify_unknown_failover "$master_name" "$sentinel" "$initial_master" || return 1
          return 0 ;;
        4) continue ;;
        *) return 1 ;;
      esac
    done
    if (( attempt < failover_retry_attempts )); then
      check_budget "$((failover_retry_interval + cli_timeout * 2))" || break
      sleep_when_ut_mode_false "$failover_retry_interval"
    fi
  done
  echo "All Sentinel failover attempts failed." >&2
  return 1
}

resolve_candidate_pod() {
  local candidate=$KB_SWITCHOVER_CANDIDATE_FQDN pod
  local -a pods matches=()
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  for pod in "${pods[@]}"; do
    if [[ $pod == "$candidate" || $pod == "$candidate".* ]]; then
      matches+=("$pod")
    fi
  done
  if (( ${#matches[@]} != 1 )); then
    echo "Expected exactly one pod matching candidate $candidate" >&2
    return 1
  fi
  CANDIDATE_POD=${matches[0]}
}

record_priorities_and_runids() {
  local pod reply priority runid
  local -a pods
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  for pod in "${pods[@]}"; do
    if ! reply=$(data_cli "$pod" "$redis_service_port" CONFIG GET replica-priority) ||
       ! priority=$(sed -n '2p' <<< "$reply") || [[ ! $priority =~ ^-?[0-9]+$ ]]; then
      echo "Failed to get replica-priority for $pod" >&2
      return 1
    fi
    if ! reply=$(data_cli "$pod" "$redis_service_port" INFO server) ||
       ! runid=$(sed -n 's/^run_id://p' <<< "$reply") || [[ ! $runid =~ ^[[:xdigit:]]{40}$ ]]; then
      echo "Failed to get run_id for $pod" >&2
      return 1
    fi
    ORIGINAL_PRIORITIES[$pod]=$priority
    RUN_IDS[$pod]=$runid
  done
}

arm_restore_guard() {
  trap 'restore_guard_on_exit' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
}

restore_guard_on_exit() {
  local exit_rc=$?
  trap '' TERM INT
  set +e
  if [[ $RESTORE_ATTEMPTED == false ]]; then
    if ! restore_priorities || (( ${#PENDING_RESTORE[@]} )); then
      if (( exit_rc == 0 )); then exit_rc=1; fi
    fi
  fi
  exit "$exit_rc"
}

set_priority() {
  local reply
  reply=$(data_cli "$1" "$redis_service_port" CONFIG SET replica-priority "$2") || return 1
  [[ $reply == OK ]]
}

apply_candidate_priorities() {
  local primary=$1 pod original expected
  local -a pods
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  for pod in "${pods[@]}"; do
    [[ $pod != "$primary" ]] || continue
    original=${ORIGINAL_PRIORITIES[$pod]}
    # Keep only the candidate eligible when Sentinel selects a replica.
    expected=0
    if [[ $pod == "$CANDIDATE_POD" ]]; then
      expected=$original
      if [[ $original == 0 ]]; then expected=1; fi
    fi
    EXPECTED_PRIORITIES[$pod]=$expected
    [[ $original != "$expected" ]] || continue

    # A timed-out SET may already have taken effect on the server.
    check_budget || return 1
    PENDING_RESTORE[$pod]=1
    if ! set_priority "$pod" "$expected"; then
      if ! poll_sleep || ! set_priority "$pod" "$expected"; then
        echo "Failed to set replica-priority for $pod" >&2
        return 1
      fi
    fi
  done
}

# --raw flattens each replica into alternating key and value lines.
parse_sentinel_replicas() {
  awk '
    # Bash read collapses consecutive tabs, so preserve empty columns.
    function field(value) { return value == "" ? "-" : value }
    function emit() {
      if (runid != "") printf "%s\t%s\t%s\t%s\t%s\t%s\n", runid, field(priority),
        field(flags), field(link), field(refresh), field(ping)
    }
    NR % 2 { key = $0; next }
    key == "name" { emit(); runid = priority = flags = link = refresh = ping = "" }
    key == "runid" { runid = $0 }
    key == "slave-priority" { priority = $0 }
    key == "flags" { flags = $0 }
    key == "master-link-status" { link = $0 }
    key == "info-refresh" { refresh = $0 }
    key == "last-ok-ping-reply" { ping = $0 }
    END { emit() }
  '
}

sentinel_view_matches() {
  local pod runid priority flags link refresh ping down
  local -A priorities=()
  VIEW_MISMATCH=
  while IFS=$'\t' read -r runid priority flags link refresh ping; do
    [[ $runid =~ ^[[:xdigit:]]{40}$ ]] || continue
    priorities[$runid]=$priority
    case ",$flags," in
      *,s_down,*|*,o_down,*|*,disconnected,*) down=true ;;
      *) down=false ;;
    esac
    if [[ $runid == "${RUN_IDS[$CANDIDATE_POD]}" ]]; then
      if [[ $down == true ]]; then
        VIEW_MISMATCH="candidate flags $flags"
      elif [[ $link != ok ]]; then
        VIEW_MISMATCH="candidate master-link-status $link"
      elif [[ ! $refresh =~ ^[0-9]+$ ]] || (( 10#$refresh > max_info_refresh_ms )); then
        VIEW_MISMATCH="candidate info-refresh ${refresh}ms"
      elif [[ ! $ping =~ ^[0-9]+$ ]] || (( 10#$ping > max_ping_reply_ms )); then
        VIEW_MISMATCH="candidate last-ok-ping-reply ${ping}ms"
      fi
    elif [[ $down == false && $priority != 0 ]]; then
      VIEW_MISMATCH="eligible non-candidate replica $runid priority $priority"
    fi
    [[ -z $VIEW_MISMATCH ]] || return 1
  done <<< "$1"

  # Even a down pod must have synced its priority in case it reconnects.
  for pod in "${!EXPECTED_PRIORITIES[@]}"; do
    runid=${RUN_IDS[$pod]}
    if [[ ${priorities[$runid]} != "${EXPECTED_PRIORITIES[$pod]}" ]]; then
      VIEW_MISMATCH="$pod priority not synced"
      return 1
    fi
  done
}

wait_sentinel_priority_sync() {
  local sentinel reply view master=${CUSTOM_SENTINEL_MASTER_NAME:-$REDIS_COMPONENT_NAME}
  local reason=
  local -a sentinels
  IFS=, read -ra sentinels <<< "$SENTINEL_POD_FQDN_LIST"
  SYNCED_SENTINEL=
  phase_deadline=$((script_start + (sync_budget < work_budget ? sync_budget : work_budget)))
  while check_budget; do
    for sentinel in "${sentinels[@]}"; do
      check_budget || break 2
      reply=$(sent_cli "$sentinel" "$SENTINEL_SERVICE_PORT" SENTINEL REPLICAS "$master") || continue
      view=$(parse_sentinel_replicas <<< "$reply") || continue
      [[ -n $view ]] || continue

      if ! sentinel_view_matches "$view"; then
        reason="$sentinel: $VIEW_MISMATCH"
        continue
      fi
      SYNCED_SENTINEL=$sentinel
      break 2
    done
    poll_sleep || break
  done
  phase_deadline=$((script_start + work_budget))
  if [[ -z $SYNCED_SENTINEL ]]; then
    echo "sentinel priority sync timed out${reason:+: $reason}" >&2
    return 1
  fi
}

trigger_failover_on_synced_sentinel() {
  local rc=0
  sentinel_failover "$SYNCED_SENTINEL" "${CUSTOM_SENTINEL_MASTER_NAME:-$REDIS_COMPONENT_NAME}" || rc=$?
  case $rc in
    0) return 0 ;;
    1)
      echo "sentinel failover connection failed on $SYNCED_SENTINEL; verifying candidate promotion" >&2
      return 0 ;;
    124)
      echo "sentinel failover timed out on $SYNCED_SENTINEL; verifying candidate promotion" >&2
      return 0 ;;
    *)
      echo "sentinel failover failed" >&2
      return 1 ;;
  esac
}

wait_candidate_promotion() {
  local pod role reason=
  local -a pods
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  while check_budget; do
    reason=
    if role=$(check_redis_role "$CANDIDATE_POD") && [[ $role == primary ]]; then
      # Sentinel can promote the candidate before demoting the old primary.
      for pod in "${pods[@]}"; do
        [[ $pod != "$CANDIDATE_POD" ]] || continue
        if ! check_budget; then
          reason="insufficient time to check $pod"
          break 2
        fi
        if role=$(check_redis_role "$pod") && [[ $role == secondary ]]; then
          continue
        fi
        if [[ $role == primary ]]; then
          reason="Multiple primaries detected: $CANDIDATE_POD and $pod"
        else
          reason="could not confirm $pod is secondary"
        fi
        break
      done
      [[ -z $reason ]] && return 0
    fi
    poll_sleep || break
  done
  echo "candidate promotion timed out${reason:+: $reason}" >&2
  return 1
}

restore_priorities() {
  trap '' TERM INT
  RESTORE_ATTEMPTED=true
  phase_deadline=$((script_start + restore_deadline))
  (( ${#PENDING_RESTORE[@]} )) || return 0

  local pod
  local -a pods
  IFS=, read -ra pods <<< "$REDIS_POD_FQDN_LIST"
  while check_budget; do
    for pod in "${pods[@]}"; do
      [[ -n ${PENDING_RESTORE[$pod]} ]] || continue
      check_budget || break 2
      if set_priority "$pod" "${ORIGINAL_PRIORITIES[$pod]}"; then
        unset "PENDING_RESTORE[$pod]"
        (( ${#PENDING_RESTORE[@]} )) || return 0
      fi
    done
    poll_sleep || break
  done
  for pod in "${!PENDING_RESTORE[@]}"; do
    echo "failed to restore replica-priority for $pod (original=${ORIGINAL_PRIORITIES[$pod]})" >&2
  done
  return 1
}

run_candidate_switchover() {
  local role primary
  resolve_candidate_pod || return 1
  if ! role=$(check_redis_role "$CANDIDATE_POD") || [[ $role != secondary ]]; then
    echo "Error: Candidate node $CANDIDATE_POD is not in secondary role" >&2
    return 1
  fi
  primary=$(check_redis_kernel_status) || return 1
  if [[ $primary == "$CANDIDATE_POD" ]]; then
    echo "Candidate $CANDIDATE_POD became primary during preflight" >&2
    return 1
  fi
  record_priorities_and_runids || return 1
  arm_restore_guard || return 1
  apply_candidate_priorities "$primary" || return 1
  wait_sentinel_priority_sync || return 1
  trigger_failover_on_synced_sentinel || return 1
  wait_candidate_promotion
}

switchover_with_candidate() {
  local rc=0
  script_start=$(budget_now)
  phase_deadline=$((script_start + work_budget))
  run_candidate_switchover || rc=1
  restore_priorities || rc=1
  return "$rc"
}

switchover_without_candidate() {
  local initial_master
  script_start=$(budget_now)
  phase_deadline=$((script_start + work_budget))
  initial_master=$(check_redis_kernel_status) || return 1
  execute_sentinel_failover "$CUSTOM_SENTINEL_MASTER_NAME" "$initial_master" || return 1
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
set -ex
load_common_library
check_environment_exist || exit 1
if is_empty "$KB_SWITCHOVER_CANDIDATE_FQDN"; then
  switchover_without_candidate || exit 1
else
  switchover_with_candidate || exit 1
fi
