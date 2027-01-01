# shellcheck shell=bash

Describe "MariaDB replication entrypoint shutdown"
  setup() {
    test_dir=$(mktemp -d)
    : > "$test_dir/log"
    term_log="stop-mariadbd label=signal-TERM term pids="
    sed -n '
      /^stop_mariadbd_process() {$/,/^}$/p
      /^handle_shutdown_signal() {$/,/^}$/p
      /^trap .*handle_shutdown_signal/p
    ' "${SHELLSPEC_CWD:?}/addons/mariadb/scripts/replication-entrypoint.sh" > "$test_dir/entrypoint.sh"
    cat >> "$test_dir/entrypoint.sh" <<'BASH'
prestop_watchdog_log() { echo "$1" >> "$dir/log"; }
dir=$1
if [ "$2" = running ]; then
  mariadbd_pids() { kill -0 "$MARIADB_PID" 2>/dev/null && echo "$MARIADB_PID"; }
  (
    trap 'trap "" TERM; sleep 0.6; exit 0' TERM
    touch "$dir/ready"
    while :; do sleep 0.05; done
  ) &
else
  mariadbd_pids() { :; }
  touch "$dir/ready"
  sleep 60 &
fi
MARIADB_PID=$!
echo "$MARIADB_PID" > "$dir/pid"
wait "$MARIADB_PID"
BASH
  }

  cleanup() {
    if [ -s "$test_dir/pid" ]; then
      kill -KILL "$(cat "$test_dir/pid")" 2>/dev/null || true
    fi
    if [ -n "${entry_pid:-}" ]; then
      kill -KILL "$entry_pid" 2>/dev/null || true
      wait "$entry_pid" 2>/dev/null || true
    fi
    rm -rf "${test_dir:?}"
  }
  BeforeEach "setup"
  AfterEach "cleanup"

  shutdown() {
    local i child_pid rc=0
    bash "$test_dir/entrypoint.sh" "$test_dir" "$1" >/dev/null 2>&1 &
    entry_pid=$!
    for ((i=0; i<150; i++)); do
      [ -f "$test_dir/ready" ] && [ -s "$test_dir/pid" ] && break
      sleep 0.02
    done
    [ "$i" -lt 150 ] || return 1
    child_pid=$(cat "$test_dir/pid")
    kill -TERM "$entry_pid" || return 1
    if [ "$1" = running ]; then
      for ((i=0; i<150; i++)); do
        kill -0 "$entry_pid" 2>/dev/null || break
        if grep -qF "$term_log" "$test_dir/log" 2>/dev/null; then
          kill -TERM "$entry_pid" || return 1
          repeated=yes
          break
        fi
        sleep 0.02
      done
      [ "$i" -lt 150 ] || return 1
    fi
    wait "$entry_pid" 2>/dev/null || rc=$?
    child_state=gone
    if kill -0 "$child_pid" 2>/dev/null; then child_state=alive; fi
    entry_pid=
    term_count=$(grep -cF "$term_log" "$test_dir/log") || true
    return "$rc"
  }

  It "forwards TERM and stops mariadbd only once on repeated TERM"
    When call shutdown running
    The status should equal 143
    The variable child_state should equal gone
    The variable repeated should equal yes
    The variable term_count should equal 1
  End

  It "reaps the wrapper on TERM before it execs mariadbd"
    When call shutdown wrapper
    The status should equal 143
    The variable child_state should equal gone
  End
End
