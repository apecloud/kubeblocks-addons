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
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -e".
  set -ex;
}

load_common_library() {
  # the common.sh scripts is mounted to the same path which is defined in the cmpd.spec.scripts
  common_library_file="/scripts/common.sh"
  # shellcheck disable=SC1090
  source "${common_library_file}"
}

run_with_probe_timeout() {
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 1 2 "$@"
  else
    "$@"
  fi
}

check_redis_sentinel_ok() {
  unset_xtrace_when_ut_mode_false
  local port="${SENTINEL_SERVICE_PORT:-26379}" response status
  if is_empty "$SENTINEL_PASSWORD"; then
    # shellcheck disable=SC2086
    response=$(run_with_probe_timeout redis-cli --no-auth-warning $REDIS_CLI_TLS_CMD -h localhost -p "$port" ping)
  else
    # shellcheck disable=SC2086
    response=$(REDISCLI_AUTH="$SENTINEL_PASSWORD" run_with_probe_timeout redis-cli --no-auth-warning $REDIS_CLI_TLS_CMD -h localhost -p "$port" ping)
  fi
  status=$?
  set_xtrace_when_ut_mode_false
  if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then
    echo "redis sentinel ping timed out" >&2
    return 1
  fi
  if [ "$response" != "PONG" ]; then
    echo "redis sentinel ping failed, response: $response" >&2
    return 1
  fi
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# main
load_common_library
check_redis_sentinel_ok || exit 1
