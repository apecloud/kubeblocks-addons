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
# you should set ut_mode="true" when you want to run the script in shellspec file.
#
# shellcheck disable=SC2034
ut_mode="false"
test || __() { :; }

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

# Keep stderr separate. redis-cli can exit successfully on a RESP error.
sent_cli() {
  local host=$1 port=$2 reply first
  local -a tls_args
  shift 2
  read -r -a tls_args <<< "${REDIS_CLI_TLS_CMD:-}"
  set -- redis-cli "${tls_args[@]}" --raw --no-auth-warning -h "$host" -p "$port" "$@"
  if [[ -n ${SENTINEL_PASSWORD:-} ]]; then
    reply=$(REDISCLI_AUTH="$SENTINEL_PASSWORD" timeout "${cli_timeout:-5}" "$@") || return 1
  else
    reply=$(unset REDISCLI_AUTH; timeout "${cli_timeout:-5}" "$@") || return 1
  fi
  reply=${reply//$'\r'/}
  [[ -z $reply ]] || printf '%s\n' "$reply"
  first=${reply%%$'\n'*}
  if [[ $first != OK && $first =~ ^[A-Z][A-Z_]+(\ |$) ]]; then
    return 2
  fi
  return 0
}

sentinel_converge_timeout=30

parse_sentinel_env() {
  local var entry host port default_port=${SENTINEL_SERVICE_PORT:-26379}
  local -a entries
  for var in KB_LEAVE_MEMBER_POD_NAME KB_LEAVE_MEMBER_POD_FQDN SENTINEL_POD_FQDN_LIST; do
    if [[ -z ${!var} ]]; then
      echo "Missing required variable $var" >&2
      return 1
    fi
  done

  leave_name=$KB_LEAVE_MEMBER_POD_NAME
  leave_fqdn=${KB_LEAVE_MEMBER_POD_FQDN%%:*}
  sentinel_port=$default_port
  if [[ $KB_LEAVE_MEMBER_POD_FQDN == *:* ]]; then
    sentinel_port=${KB_LEAVE_MEMBER_POD_FQDN##*:}
  fi
  survivor_hosts=()
  survivor_ports=()
  IFS=, read -r -a entries <<< "$SENTINEL_POD_FQDN_LIST"
  for entry in "${entries[@]}"; do
    host=${entry%%:*}
    port=$default_port
    if [[ $entry == *:* ]]; then port=${entry##*:}; fi
    if [[ -z $host || ! $port =~ ^[0-9]+$ ]]; then
      echo "Invalid SENTINEL_POD_FQDN_LIST entry" >&2
      return 1
    fi
    if [[ ${host%%.*} == "$leave_name" ]]; then
      sentinel_port=$port
    else
      survivor_hosts+=("$host")
      survivor_ports+=("$port")
    fi
  done
  [[ -n $leave_fqdn && $sentinel_port =~ ^[0-9]+$ ]]
}

# --raw flattens each record to alternating key and value lines. A nonempty
# reply without the requested field is not an empty collection.
kv_values() {
  local output=$1 field=$2 key value count=0 records=0
  [[ -n $output ]] || return 0
  while IFS= read -r key; do
    [[ -n $key ]] && IFS= read -r value || return 1
    if [[ $key == name ]]; then ((records+=1)); fi
    [[ $key == "$field" ]] || continue
    [[ -n $value ]] || return 1
    if [[ $field == runid && ! $value =~ ^[[:xdigit:]]{40}$ ]]; then return 1; fi
    printf '%s\n' "$value"
    ((count+=1))
  done <<< "$output"
  ((count > 0 && (records == 0 || records == count)))
}

leave_on_leaving_sentinel() {
  local attempt output names master reply rc
  for ((attempt=1; attempt<=3; attempt++)); do
    rc=0
    output=$(sent_cli "$leave_fqdn" "$sentinel_port" SENTINEL MASTERS) || rc=$?
    if ((rc == 0)); then break; fi
    ((rc == 1)) || return 1
    if ((attempt == 3)); then
      echo "Warning: leaving Sentinel $leave_name not reachable, checking survivors" >&2
      return 0
    fi
    sleep_when_ut_mode_false 1
  done

  [[ -n $output ]] || return 0
  names=$(kv_values "$output" name) || return 1
  while IFS= read -r master; do
    rc=0
    reply=$(sent_cli "$leave_fqdn" "$sentinel_port" SENTINEL REMOVE "$master") || rc=$?
    if ((rc == 2)) && [[ $reply == "ERR No such master" || $reply == "ERR No such master "* ]]; then
      continue
    fi
    [[ $rc == 0 && $reply == OK ]] || return 1
  done <<< "$names"
  output=$(sent_cli "$leave_fqdn" "$sentinel_port" SENTINEL MASTERS) || return 1
  [[ -z $output ]]
}

collect_survivor_state() {
  local i host port runid output
  for i in "${!survivor_hosts[@]}"; do
    host=${survivor_hosts[i]}
    port=${survivor_ports[i]}
    runid=$(sent_cli "$host" "$port" SENTINEL MYID) || return 1
    [[ $runid =~ ^[[:xdigit:]]{40}$ ]] || return 1
    survivor_runids[i]=$runid
    output=$(sent_cli "$host" "$port" SENTINEL MASTERS) || return 1
    survivor_masters[$host]=$(kv_values "$output" name) || return 1
  done
}

# Use the same sets for the reset decision and for both convergence checks.
compare_sentinels() {
  local index=$1 master=$2 j output ids id
  local -A expected=() known=()
  for j in "${!survivor_hosts[@]}"; do
    ((j != index)) || continue
    if [[ $'\n'${survivor_masters[${survivor_hosts[j]}]}$'\n' == *$'\n'"$master"$'\n'* ]]; then
      expected[${survivor_runids[j]}]=1
    fi
  done
  output=$(sent_cli "${survivor_hosts[index]}" "${survivor_ports[index]}" SENTINEL SENTINELS "$master") || return 1
  ids=$(kv_values "$output" runid) || return 1
  stale=false
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    known[$id]=1
    if [[ -z ${expected[$id]} ]]; then stale=true; fi
  done <<< "$ids"
  converged=false
  if [[ $stale == false && ${#known[@]} == "${#expected[@]}" ]]; then converged=true; fi
}

sentinel_now() {
  echo "$SECONDS"
}

compare_sentinels_before_deadline() {
  local deadline=$3 cli_timeout
  # sent_cli reads this local timeout only during the convergence probe.
  cli_timeout=$((deadline - $(sentinel_now)))
  ((cli_timeout > 0)) || return 1
  if ((cli_timeout > 5)); then cli_timeout=5; fi
  compare_sentinels "$1" "$2" || return 1
  (( $(sentinel_now) < deadline ))
}

reset_stale_survivors() {
  local i master reply deadline stale converged
  for i in "${!survivor_hosts[@]}"; do
    while IFS= read -r master; do
      [[ -n $master ]] || continue
      compare_sentinels "$i" "$master" || return 1
      [[ $stale == true ]] || continue
      reply=$(sent_cli "${survivor_hosts[i]}" "${survivor_ports[i]}" SENTINEL RESET "$master") || return 1
      [[ $reply =~ ^[0-9]+$ ]] || return 1
      deadline=$(( $(sentinel_now) + sentinel_converge_timeout ))
      while (( $(sentinel_now) < deadline )); do
        sleep_when_ut_mode_false 1
        compare_sentinels_before_deadline "$i" "$master" "$deadline" || return 1
        [[ $converged == true ]] && break
      done
      [[ $converged == true ]] || return 1
    done <<< "${survivor_masters[${survivor_hosts[i]}]}"
  done
}

verify_survivors() {
  local deadline i master stale converged agreed
  deadline=$(( $(sentinel_now) + sentinel_converge_timeout ))
  while (( $(sentinel_now) < deadline )); do
    agreed=true
    for i in "${!survivor_hosts[@]}"; do
      while IFS= read -r master; do
        [[ -n $master ]] || continue
        compare_sentinels_before_deadline "$i" "$master" "$deadline" || return 1
        if [[ $converged != true ]]; then agreed=false; fi
      done <<< "${survivor_masters[${survivor_hosts[i]}]}"
    done
    [[ $agreed == true ]] && return 0
    sleep_when_ut_mode_false 1
  done
  return 1
}

sentinel_member_leave() {
  local leave_name leave_fqdn sentinel_port
  local -a survivor_hosts survivor_ports survivor_runids
  local -A survivor_masters
  parse_sentinel_env || return 1
  leave_on_leaving_sentinel || { echo "Failed to clear monitors on $leave_name" >&2; return 1; }
  collect_survivor_state || { echo "Cannot read Sentinel survivor state" >&2; return 1; }
  reset_stale_survivors || { echo "Failed to reconcile stale Sentinel peers" >&2; return 1; }
  verify_survivors || { echo "Sentinel peer views did not converge" >&2; return 1; }
}

# Stop here when sourced by ShellSpec.
${__SOURCED__:+false} : || return 0

load_common_library || exit 1
sentinel_member_leave || exit 1
exit 0
