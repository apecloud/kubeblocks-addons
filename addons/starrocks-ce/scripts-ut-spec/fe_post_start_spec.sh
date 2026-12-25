# shellcheck shell=bash

Describe "StarRocks FE postStart"
  setup() {
    fixture=$(mktemp -d)
    export fixture
    ln -s "$(command -v sleep)" "$fixture/sleep"
    cat > "$fixture/mysql" <<'MYSQL'
#!/bin/bash
# Fail assertions without recording credentials or SQL in the call trace.
expected=${STARROCKS_PASSWORD:-$MYSQL_PWD_FROM_PARENT}
case "$*" in
  *"$expected"*|*"$MYSQL_PWD_FROM_PARENT"*|*"-p"*) echo unsafe >> "$fixture/calls" ;;
esac
echo "$STARROCKS_PASSWORD"
echo "$MYSQL_PWD_FROM_PARENT" >&2
if [[ "$*" == "--connect-timeout=1 -h127.0.0.1 -uroot -P9030 -e show databases" &&
      "$MYSQL_PWD" == "$expected" ]]; then
  phase=query
elif [[ "$*" == "--connect-timeout=1 -h127.0.0.1 -uroot -P9030" && -z "$MYSQL_PWD" ]] &&
     IFS= read -r sql && [[ "$sql" == "SET PASSWORD = PASSWORD('$expected');" ]]; then
  phase=set-password
else
  echo invalid >> "$fixture/calls"
  exit 1
fi
echo "$phase" >> "$fixture/calls"
case "$scenario:$phase" in
  restart:query) exit 0 ;;
  cold:query|retry:query) [[ -f "$fixture/initialized" ]]; exit $? ;;
  cold:set-password|retry:set-password)
    if [[ $scenario == retry && ! -f "$fixture/failed" ]]; then
      : > "$fixture/failed"
      exit 1
    fi
    : > "$fixture/initialized"
    exit 0 ;;
  hang-query:query|hang-set:set-password)
    echo "$$" >> "$fixture/pids"
    trap '' TERM
    exec sleep 8 ;;
esac
exit 1
MYSQL
    chmod +x "$fixture/mysql"
  }
  BeforeEach 'setup'

  children_stopped() {
    local pid
    [[ -s "$fixture/pids" ]] || return 1
    while read -r pid; do
      if kill -0 "$pid" 2>/dev/null; then return 1; fi
    done < "$fixture/pids"
  }

  cleanup() {
    local pid
    if [[ -f "$fixture/pids" ]]; then
      while read -r pid; do
        kill -KILL "$pid" 2>/dev/null || :
      done < "$fixture/pids"
    fi
    rm -rf "$fixture"
  }
  AfterEach 'cleanup'

  invoke_hook() {
    # Only mysql and sleep are available, even on hosts with GNU timeout.
    PATH="$fixture" POD_NAME="starrocks-fe-${2:-0}" scenario="$1" \
      STARROCKS_PASSWORD="${5-5fakePassword}" MYSQL_PWD="other-secret" MYSQL_PWD_FROM_PARENT="other-secret" \
      POST_START_TIMEOUT_SECS="${3:-2}" POST_START_MYSQL_COMMAND_TIMEOUT_SECS="${4:-5}" \
      "$BASH" ../scripts/fe-post-start.sh
  }

  run_hook() {
    local start=$SECONDS rc=0
    invoke_hook "$@" || rc=$?
    if (( SECONDS - start > ${3:-2} + 1 )); then echo "deadline exceeded" >&2; fi
    return "$rc"
  }

  It "skips nonzero FE ordinals"
    When call run_hook restart 1
    The status should be success
    The path "$fixture/calls" should not be exist
  End

  It "uses the existing password on restart"
    When call run_hook restart
    The status should be success
    The contents of file "$fixture/calls" should equal "query"
  End

  It "sets the password with empty credentials then verifies it"
    When call run_hook cold 0 5
    The status should be success
    The contents of file "$fixture/calls" should equal "query
set-password
query"
  End

  It "uses MYSQL_PWD for both steps when STARROCKS_PASSWORD is empty"
    When call run_hook cold 0 5 5 ""
    The status should be success
    The path "$fixture/initialized" should be exist
  End

  It "recovers after the first password change fails"
    When call run_hook retry 0 6
    The status should be success
    The path "$fixture/failed" should be exist
    The path "$fixture/initialized" should be exist
  End

  It "ignores the memberLeave command timeout"
    export MYSQL_COMMAND_TIMEOUT_SECS=invalid
    When call run_hook restart
    The status should be success
    The contents of file "$fixture/calls" should equal "query"
  End

  Describe "invalid timeouts"
    # Keep untrusted values out of the helper's deadline arithmetic.
    # shellcheck disable=SC2016
    subscript='a[$(: > "$fixture/executed")]'
    Parameters
      0 5
      08 5
      5m 5
      STARROCKS_PASSWORD 5
      "$subscript" 5
      2 0
      2 08
      2 5m
      2 STARROCKS_PASSWORD
      2 "$subscript"
    End

    It "rejects budget '$1' and command limit '$2' before invoking mysql"
      When call invoke_hook restart 0 "$1" "$2"
      The status should equal 1
      The output should equal ""
      The stderr should equal "FE postStart requires positive integer timeouts"
      The path "$fixture/calls" should not be exist
      The path "$fixture/executed" should not be exist
    End
  End

  It "reports only a sanitized timeout when both calls keep failing"
    When call run_hook unavailable
    The status should equal 1
    The stderr should match pattern "FE postStart timed out after 2s (phase=*)"
    The contents of file "$fixture/calls" should include "query
set-password"
  End

  It "clamps a hung query to the remaining budget without timeout"
    When call run_hook hang-query
    The status should equal 1
    Assert children_stopped
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$fixture/calls" should equal "query"
  End

  It "clamps a hung password change to the remaining budget"
    When call run_hook hang-set
    The status should equal 1
    Assert children_stopped
    The stderr should equal "FE postStart timed out after 2s (phase=set-password)"
    The contents of file "$fixture/calls" should equal "query
set-password"
  End

  It "allows a password attempt after the per-query limit"
    When call run_hook hang-query 0 3 1
    The status should equal 1
    Assert children_stopped
    The stderr should match pattern "FE postStart timed out after 3s (phase=*)"
    The contents of file "$fixture/calls" should include "query
set-password"
  End
End
