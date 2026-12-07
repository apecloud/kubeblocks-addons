#!/bin/bash

role_probe_error() {
  printf 'orc role probe failed: %s\n' "$*" >&2
  return 1
}

run_orc_role_probe() {
  local budget="${ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS:-4}"
  local pid timer_pid='' rc=0
  # A zero duration disables GNU timeout. An exhausted budget must fail closed.
  if [[ ! $budget =~ ^[0-9]*\.?[0-9]*$ || $budget != *[1-9]* ]]; then
    role_probe_error "no time left for Orchestrator queries (rc=124)"
    return 1
  fi

  # One timer covers both queries. KILL at the client deadline leaves the gap
  # to the action timeout (4s vs 5s by default) for reaping and closing pipes.
  set -m
  if command -v timeout >/dev/null 2>&1; then
    timeout -s KILL "${budget}s" "$BASH" "$0" --lookup &
    pid=$!
  else
    probe_orchestrator_role &
    pid=$!
    (
      set +m
      sleep "$budget"
      kill -KILL -- "-$pid"
    ) >/dev/null 2>&1 &
    timer_pid=$!
  fi
  set +m

  wait "$pid" 2>/dev/null || rc=$?
  if [[ -n $timer_pid ]]; then
    kill -KILL -- "-$timer_pid" 2>/dev/null || :
    wait "$timer_pid" 2>/dev/null || :
  fi
  if [[ $rc == 124 || $rc == 137 ]]; then
    kill -KILL -- "-$pid" 2>/dev/null || :
    role_probe_error "Orchestrator role query deadline exceeded (rc=124)"
    return 1
  fi
  return "$rc"
}

probe_orchestrator_role() {
  local master_info master_from_orc replicas replica rc
  local client="${ORC_ROLE_PROBE_CLIENT_BIN:-/kubeblocks/orchestrator-client}"
  # Client pipelines must inherit the worker's process group.
  set +m

  master_info=$("$client" -c which-cluster-master -i "${KB_AGENT_POD_NAME}")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    role_probe_error "cannot determine master (rc=${rc})"
    return 1
  fi
  if [ -z "$master_info" ]; then
    role_probe_error "master query returned empty output"
    return 1
  fi

  master_from_orc="${master_info%%:*}"
  if [ "$master_from_orc" = "${KB_AGENT_POD_NAME}" ]; then
    printf 'primary'
    return 0
  fi

  replicas=$("$client" -c which-cluster-instances -i "${master_from_orc}")
  rc=$?
  if [ "$rc" -ne 0 ]; then
    role_probe_error "cannot list replicas for ${master_from_orc} (rc=${rc})"
    return 1
  fi
  for replica in $replicas; do
    if [ "${replica%%:*}" = "${KB_AGENT_POD_NAME}" ]; then
      printf 'secondary'
      return 0
    fi
  done

  role_probe_error "pod ${KB_AGENT_POD_NAME} is absent from Orchestrator topology rooted at ${master_from_orc}"
  return 1
}

if [[ ${1:-} == --lookup ]]; then
  probe_orchestrator_role
else
  role=$(run_orc_role_probe) || exit $?
  printf '%s' "$role"
fi
