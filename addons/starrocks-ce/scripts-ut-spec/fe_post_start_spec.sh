# shellcheck shell=bash

Describe "StarRocks FE postStart"
  setup() {
    fixture=$(mktemp -d)
    export fixture
    ln -s "$(command -v sleep)" "$fixture/sleep"
    cat > "$fixture/mysql" <<'MYSQL'
#!/bin/bash
# Fail assertions without recording credentials or SQL in the call trace.
case "$*" in
  *"$STARROCKS_PASSWORD"*|*"$MYSQL_PWD_FROM_PARENT"*|*"-p"*) echo unsafe >> "$fixture/calls" ;;
esac
echo "$STARROCKS_PASSWORD"
echo "$MYSQL_PWD_FROM_PARENT" >&2
if [[ "$*" == "--connect-timeout=1 -h127.0.0.1 -uroot -P9030 -e show databases" &&
      "$MYSQL_PWD" == "$STARROCKS_PASSWORD" ]]; then
  phase=query
elif [[ "$*" == "--connect-timeout=1 -h127.0.0.1 -uroot -P9030" && -z "$MYSQL_PWD" ]] &&
     IFS= read -r sql && [[ "$sql" == "SET PASSWORD = PASSWORD('$STARROCKS_PASSWORD');" ]]; then
  phase=set-password
else
  echo invalid >> "$fixture/calls"
  exit 1
fi
echo "$phase" >> "$fixture/calls"
case "$scenario:$phase" in
  restart:query) exit 0 ;;
  cold:query) [[ -f "$fixture/initialized" ]]; exit $? ;;
  cold:set-password) : > "$fixture/initialized"; exit 0 ;;
  hang-query:query|hang-set:set-password)
    trap '' TERM
    exec sleep 8 ;;
esac
exit 1
MYSQL
    chmod +x "$fixture/mysql"
  }
  BeforeEach 'setup'

  cleanup() {
    rm -rf "$fixture"
  }
  AfterEach 'cleanup'

  run_hook() {
    local start=$SECONDS rc=0
    # Only mysql and sleep are available, even on hosts with GNU timeout.
    PATH="$fixture" POD_NAME="starrocks-fe-${2:-0}" scenario="$1" \
      STARROCKS_PASSWORD="test-secret" MYSQL_PWD="other-secret" MYSQL_PWD_FROM_PARENT="other-secret" \
      POST_START_TIMEOUT_SECS="${3:-2}" MYSQL_COMMAND_TIMEOUT_SECS="${4:-5}" \
      "$BASH" ../scripts/fe-post-start.sh || rc=$?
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
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$fixture/calls" should equal "query"
  End

  It "clamps a hung password change to the remaining budget"
    When call run_hook hang-set
    The status should equal 1
    The stderr should equal "FE postStart timed out after 2s (phase=set-password)"
    The contents of file "$fixture/calls" should equal "query
set-password"
  End

  It "allows a password attempt after the per-query limit"
    When call run_hook hang-query 0 3 1
    The status should equal 1
    The stderr should match pattern "FE postStart timed out after 3s (phase=*)"
    The contents of file "$fixture/calls" should include "query
set-password"
  End
End
