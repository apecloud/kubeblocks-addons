# shellcheck shell=bash

Describe "StarRocks FE postStart"
  setup() {
    fixture=$(mktemp -d)
    export fixture
    export FE_LOG_FILE="$fixture/fe.log" FE_LOG_TARGET="$fixture/stdout"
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
      STARROCKS_PASSWORD="${5-5fakePassword}" MYSQL_PWD="${6-other-secret}" MYSQL_PWD_FROM_PARENT="${6-other-secret}" \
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
    The path "$FE_LOG_TARGET" should not be exist
    The path "$fixture/calls" should not be exist
  End

  It "uses the existing password on restart"
    When call run_hook restart
    The status should be success
    The path "$FE_LOG_TARGET" should not be exist
    The contents of file "$fixture/calls" should equal "query"
  End

  It "sets the password with empty credentials then verifies it"
    When call run_hook cold 0 5
    The status should be success
    The path "$FE_LOG_TARGET" should not be exist
    The contents of file "$fixture/calls" should equal "query
set-password
query"
  End

  It "uses MYSQL_PWD for both steps when STARROCKS_PASSWORD is empty"
    When call run_hook cold 0 5 5 ""
    The status should be success
    The path "$FE_LOG_TARGET" should not be exist
    The path "$fixture/initialized" should be exist
  End

  It "recovers after the first password change fails"
    When call run_hook retry 0 6
    The status should be success
    The path "$FE_LOG_TARGET" should not be exist
    The path "$fixture/failed" should be exist
    The path "$fixture/initialized" should be exist
  End

  It "ignores the memberLeave command timeout"
    export MYSQL_COMMAND_TIMEOUT_SECS=invalid
    When call run_hook restart
    The status should be success
    The path "$FE_LOG_TARGET" should not be exist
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
      The path "$FE_LOG_TARGET" should not be exist
      The path "$fixture/executed" should not be exist
    End
  End

  It "reports only a sanitized timeout when both calls keep failing"
    When call run_hook unavailable
    The contents of file "$FE_LOG_TARGET" should include "diagnostic log unavailable or empty"
    The status should equal 1
    The stderr should match pattern "FE postStart timed out after 2s (phase=*)"
    The contents of file "$fixture/calls" should include "query
set-password"
  End

  It "appends sanitized diagnostics without losing authentication errors"
    first='a*[b]?^.$|\+&'
    second='p[]*?\/&'
    echo "prior" > "$FE_LOG_TARGET"
    cat > "$FE_LOG_FILE" <<LOG
raw $first $second $first
SQL PASSWORD('hidden one')
SET PASSWORD = PASSWORD('old value');
user IdEnTiFiEd BY "hidden two"
password=hidden3 token=hidden8 retrying
-Djavax.net.ssl.trustStorePassword=abc'FAKE_SUFFIX -Xmx8g
password=abc"FAKE_SUFFIX retrying
password='unterminated secret with spaces
password="unterminated secret with spaces
passwd: hidden4
secret="hidden five"
token=hidden6
jdbc:mysql://root:hidden7@host/db
Access denied for user 'root' (using password: YES)
LOG
    When call run_hook hang-query 0 2 5 "$first" "$second"
    The status should equal 1
    The output should equal ""
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$FE_LOG_TARGET" should equal "prior
[fe-post-start] begin budget=2s phase=query file=fe.log
raw <redacted> <redacted> <redacted>
SQL PASSWORD(<redacted>)
SET PASSWORD = PASSWORD(<redacted>);
user IdEnTiFiEd BY <redacted>
password=<redacted> token=<redacted> retrying
-Djavax.net.ssl.trustStorePassword=<redacted> -Xmx8g
password=<redacted> retrying
password=<redacted>
password=<redacted>
passwd: <redacted>
secret=<redacted>
token=<redacted>
jdbc:mysql://root:<redacted>@host/db
Access denied for user 'root' (using password: YES)
[fe-post-start] end budget=2s phase=query file=fe.log"
  End

  It "keeps only the last 200 lines"
    echo old > "$FE_LOG_FILE"
    printf 'trace %s\n' {1..200} >> "$FE_LOG_FILE"
    When call run_hook hang-query
    The status should equal 1
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$FE_LOG_TARGET" should not include "old"
    The contents of file "$FE_LOG_TARGET" should include "trace 1
trace 2"
    The contents of file "$FE_LOG_TARGET" should include "trace 200"
  End

  It "omits a lone truncated line when the password key is outside the byte window"
    printf 'password=lost-key%16376s' x > "$FE_LOG_FILE"
    When call run_hook hang-query
    The status should equal 1
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$FE_LOG_TARGET" should not include "lost-key"
    The contents of file "$FE_LOG_TARGET" should include "truncated"
  End

  run_with_full_pipe() {
    mkfifo "$FE_LOG_TARGET"
    python3 - "$BASH" <<'PYTHON'
import os, subprocess, sys

fd = os.open(os.environ["FE_LOG_TARGET"], os.O_RDWR | os.O_NONBLOCK)
try:
    while True:
        os.write(fd, b"x" * 4096)
except BlockingIOError:
    pass
env = dict(os.environ, PATH=os.environ["fixture"], POD_NAME="starrocks-fe-0",
           scenario="hang-query", POST_START_TIMEOUT_SECS="1", STARROCKS_PASSWORD="test")
hook = subprocess.run([sys.argv[1], "../scripts/fe-post-start.sh"], env=env, timeout=3)
sys.exit(hook.returncode)
PYTHON
  }

  It "abandons diagnostics when the log consumer stops draining a full pipe"
    When call run_with_full_pipe
    The status should equal 1
    The output should equal ""
    The stderr should equal "FE postStart timed out after 1s (phase=query)"
  End

  It "keeps the timeout result if the target cannot be opened"
    FE_LOG_TARGET="$fixture"
    echo "private" > "$FE_LOG_FILE"
    When call run_hook hang-query
    The status should equal 1
    The output should equal ""
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
  End

  It "clamps a hung query to the remaining budget without timeout"
    printf '%20000s partial line\nlast line\n' x > "$FE_LOG_FILE"
    When call run_hook hang-query
    The status should equal 1
    The contents of file "$FE_LOG_TARGET" should not include "partial line"
    The contents of file "$FE_LOG_TARGET" should include "last line"
    Assert children_stopped
    The stderr should equal "FE postStart timed out after 2s (phase=query)"
    The contents of file "$fixture/calls" should equal "query"
  End

  It "clamps a hung password change to the remaining budget"
    : > "$FE_LOG_FILE"
    echo "fallback trace" > "$fixture/fe.out"
    When call run_hook hang-set
    The contents of file "$FE_LOG_TARGET" should include "phase=set-password file=fe.out"
    The contents of file "$FE_LOG_TARGET" should include "fallback trace"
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
