# shellcheck shell=bash

Describe "galera-start.sh"
  setup() {
    TEST_DIR=$(mktemp -d)
    export DATA_DIR="${TEST_DIR}/data"
    export GALERA_PROC_ROOT="$TEST_DIR/proc"
    export GALERA_STOP_FLAG="$TEST_DIR/stop"
    SOCK="$TEST_DIR/mysqld.sock"
    unset GALERA_SELF_HEAL_TERM_GRACE_SECONDS
    export POD_NAME="mdb-galera-mariadb-1"
    export MARIADB_ROOT_USER="root"
    export MARIADB_ROOT_PASSWORD="secret"
    export PEER_FQDNS="mdb-galera-mariadb-0.headless.demo.svc.cluster.local,mdb-galera-mariadb-1.headless.demo.svc.cluster.local"
    export COMPONENT_REPLICAS=2
    pending="$DATA_DIR/.galera-bootstrap-pending"
    shutdown="$DATA_DIR/.galera-shutting-down"
    uuid=631a68d0-7697-11f1-923e-42be04dfa95f
    other=aaaaaaaa-7697-11f1-923e-42be04dfa95f
    zero=00000000-0000-0000-0000-000000000000
    _fsync_path() { :; }
    sleep() { :; }
    mkdir -p "${DATA_DIR}"
  }
  BeforeEach "setup"

  cleanup() {
    rm -rf "${TEST_DIR}"
    unset DATA_DIR POD_NAME MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD PEER_FQDNS
    unset GALERA_PRIMARY_PEER_WAIT_SECONDS GALERA_BOOTSTRAP_DEFER_REASON GALERA_PEER_OBSERVATION
    unset GALERA_PRIOR_GRACEFUL_SHUTDOWN GALERA_BOOTSTRAP_CATEGORY COMPONENT_REPLICAS
    unset GALERA_STOP_FLAG GALERA_PROC_ROOT SOCK GALERA_SELF_HEAL_TERM_GRACE_SECONDS
  }
  AfterEach "cleanup"

  Include ../scripts/galera-start.sh

  script_file() {
    printf "%s/addons/mariadb/scripts/galera-start.sh" "${SHELLSPEC_CWD:?}"
  }

  script_contains() {
    grep -F "$1" "$(script_file)"
  }

  write_grastate() {
    cat > "${DATA_DIR}/grastate.dat" <<EOF
uuid:    $uuid
seqno:   ${1}
safe_to_bootstrap: ${2}
EOF
  }

  record() {
    printf 'version=1\nuuid=%s\nbase=%s\nverify=%s\nrevoked=%s\n' "${4:-$uuid}" "$1" "$2" "$3"
  }

  initial() {
    printf 'version=1\ninit=1\nrevoked=%s\n' "$1"
  }

  # Model a full restart without relying on shell variables from the old pod.
  restart() {
    unset GALERA_BOOTSTRAP_CATEGORY GALERA_BOOTSTRAP_DEFER_REASON GALERA_PRIOR_GRACEFUL_SHUTDOWN
    _capture_prior_graceful_shutdown_evidence && should_bootstrap
  }

  # Both probes use the real membership logic. Only the client calls are faked.
  fake_timeout() {
    case "$*" in
      "-s KILL 60 mariadbd --user=mysql --datadir=$DATA_DIR --wsrep-recover")
        echo recovery >> "$TEST_DIR/calls"
        printf '%s\n' "${recovery-WSREP: Recovered position: $uuid:9}" >&2
        return "${recover_rc:-0}" ;;
      "3 bash -c "*) [ "${first_status:-non-Primary}" != uncertain ] ;;
      "5 mariadb "*"-P3306 --ssl=0"*wsrep_last_committed*)
        echo recheck >> "$TEST_DIR/calls"
        [ "${last_status:-non-Primary}" != uncertain ] || return 124
        printf 'wsrep_cluster_status\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_last_committed\t%s\n' \
          "${last_status:-non-Primary}" "${peer_uuid-$uuid}" "${committed-9}" ;;
      "5 mariadb "*wsrep_cluster_status*)
        echo probe >> "$TEST_DIR/calls"
        printf 'wsrep_cluster_status\t%s\n' "${first_status:-non-Primary}" ;;
      *) return 1 ;;
    esac
  }
  timeout() { fake_timeout "$@"; }

  socketless_self_heal_kills_mariadbd() {
    awk '
      index($0, "NO_SOCKET_COUNT=0") && !counter { counter = NR }
      index($0, "NO_SOCKET_THRESHOLD=\"${GALERA_SOCKETLESS_MARIADBD_THRESHOLD:-30}\"") && !threshold { threshold = NR }
      threshold && index($0, "pgrep -x mariadbd") && !detects { detects = NR }
      detects && /_restart_mariadbd_for_self_heal .* socketless$/ { restart = NR }
      restart && NR == restart + 1 && /NO_SOCKET_COUNT=0/ { reset = NR }
      END { exit(counter && counter < threshold && threshold < detects && detects < restart && restart < reset ? 0 : 1) }
    ' "$(script_file)"
  }

  socket_available_resets_socketless_counter() {
    awk '
      index($0, "if [ -S \"${SOCK}\" ]; then") { socket = NR }
      socket && index($0, "NO_SOCKET_COUNT=0") { reset = NR; exit }
      END { exit(socket && reset && socket < reset ? 0 : 1) }
    ' "$(script_file)"
  }

  Describe "_any_peer_alive()"
    It "queries peer wsrep status with TLS disabled"
      timeout() {
        echo "$*" >> "${TEST_DIR}/timeout.args"
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*) printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive quiet
      The status should be success
      The output should include "wsrep_cluster_status=Primary"
      The contents of file "${TEST_DIR}/timeout.args" should include "--ssl=0"
      The contents of file "${TEST_DIR}/timeout.args" should include "-P3306"
    End

    It "treats a port-open-but-unqueryable peer as possibly-alive (fail closed against split-brain)"
      # Port 3306 open, but the wsrep status query returns nothing (auth error
      # / SST / load). This must NOT be read as "no peer" — a live Primary we
      # cannot read would let this node bootstrap a second Primary.
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;      # port open
          *" mariadb "*) return 0 ;;      # query "runs" but prints no status
        esac
        return 1
      }
      sleep() { :; }

      When call _any_peer_alive
      The status should be success
      The output should include "unreadable after retries"
    End

    It "skips a peer that gives a clean non-Primary answer"
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*) printf "wsrep_cluster_status\tnon-Primary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive
      The status should be failure
      The output should include "not Primary, skipping"
    End

    It "treats a TCP timeout as uncertain instead of proof that the peer is absent"
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }

      When call _any_peer_alive
      The status should be success
      The output should include "reachability is uncertain"
      The variable GALERA_PEER_OBSERVATION should equal "uncertain"
    End

    It "treats an immediate TCP failure as uncertain instead of proof that the peer is absent"
      timeout() {
        case "$*" in
          *" bash -c "*) return 1 ;;
        esac
        return 1
      }

      When call _any_peer_alive
      The status should be success
      The output should include "reachability is uncertain"
      The variable GALERA_PEER_OBSERVATION should equal "uncertain"
    End

    It "keeps scanning after an uncertain peer and prefers a later explicit Primary"
      PEER_FQDNS="uncertain-peer,primary-peer"
      timeout() {
        case "$*" in
          *"/dev/tcp/uncertain-peer/3306"*) return 124 ;;
          *"/dev/tcp/primary-peer/3306"*) return 0 ;;
          *" mariadb "*"-h primary-peer "*) printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive quiet
      The status should be success
      The variable GALERA_PEER_OBSERVATION should equal "primary"
      The output should include "primary-peer is alive with wsrep_cluster_status=Primary"
    End

    It "keeps the same Primary result when the explicit Primary is listed first"
      PEER_FQDNS="primary-peer,uncertain-peer"
      timeout() {
        case "$*" in
          *"/dev/tcp/uncertain-peer/3306"*) return 124 ;;
          *"/dev/tcp/primary-peer/3306"*) return 0 ;;
          *" mariadb "*"-h primary-peer "*) printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive quiet
      The status should be success
      The variable GALERA_PEER_OBSERVATION should equal "primary"
      The output should include "primary-peer is alive with wsrep_cluster_status=Primary"
    End

    It "keeps scanning after unreadable SQL status and prefers a later explicit Primary"
      PEER_FQDNS="unreadable-peer,primary-peer"
      timeout() {
        case "$*" in
          *"/dev/tcp/unreadable-peer/3306"*|*"/dev/tcp/primary-peer/3306"*) return 0 ;;
          *" mariadb "*"-h unreadable-peer "*) return 0 ;;
          *" mariadb "*"-h primary-peer "*) printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }
      sleep() { :; }

      When call _any_peer_alive quiet
      The status should be success
      The variable GALERA_PEER_OBSERVATION should equal "primary"
      The output should include "primary-peer is alive with wsrep_cluster_status=Primary"
    End
  End

  Describe "_wait_for_primary_peer()"
    It "returns success only for an immediate explicit Primary observation"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*) printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }

      When call _wait_for_primary_peer
      The status should be success
      The output should include "wsrep_cluster_status=Primary"
    End

    It "defers when an empty peer list yields an uncertain rc=0 observation"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      PEER_FQDNS=""

      When call _wait_for_primary_peer
      The status should be failure
      The output should include "Deferring join to avoid forming a separate non-Primary Galera partition"
    End

    It "defers when the immediate observation is explicitly non-Primary"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*) printf "wsrep_cluster_status\tnon-Primary\n"; return 0 ;;
        esac
        return 1
      }

      When call _wait_for_primary_peer
      The status should be failure
      The output should include "Deferring join to avoid forming a separate non-Primary Galera partition"
    End

    It "defers when the direct peer probe times out"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }

      When call _wait_for_primary_peer
      The status should be failure
      The output should include "Deferring join to avoid forming a separate non-Primary Galera partition"
    End

    It "defers when the direct peer probe is refused"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      timeout() {
        case "$*" in
          *" bash -c "*) return 1 ;;
        esac
        return 1
      }

      When call _wait_for_primary_peer
      The status should be failure
      The output should include "Deferring join to avoid forming a separate non-Primary Galera partition"
    End

    It "defers when SQL status remains unreadable on an open peer"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=0
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*) return 0 ;;
        esac
        return 1
      }
      sleep() { :; }

      When call _wait_for_primary_peer
      The status should be failure
      The output should include "Deferring join to avoid forming a separate non-Primary Galera partition"
    End

    It "does not collapse an uncertain retry rc=0 into Primary success"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=3
      wait_probe_count=0
      sleep() { :; }
      _any_peer_alive() {
        wait_probe_count=$((wait_probe_count + 1))
        if [ "${wait_probe_count}" -eq 1 ]; then
          GALERA_PEER_OBSERVATION="non-primary"
          return 1
        fi
        GALERA_PEER_OBSERVATION="uncertain"
        return 0
      }

      When call _wait_for_primary_peer
      The status should be failure
      The output should not include "Found peer with Primary component"
    End

    It "returns success when a bounded retry explicitly observes Primary"
      GALERA_PRIMARY_PEER_WAIT_SECONDS=3
      wait_probe_count=0
      sleep() { :; }
      _any_peer_alive() {
        wait_probe_count=$((wait_probe_count + 1))
        if [ "${wait_probe_count}" -eq 1 ]; then
          GALERA_PEER_OBSERVATION="non-primary"
          return 1
        fi
        GALERA_PEER_OBSERVATION="primary"
        return 0
      }

      When call _wait_for_primary_peer
      The status should be success
      The output should include "Found peer with Primary component after 3s"
    End
  End

  Describe "peer enumeration"
    Parameters
      3 'pod-0, pod-1'
      3 'pod-0, POD-1, pod-1 ,,'
      invalid 'pod-0,pod-1,pod-2'
      missing 'pod-1'
      1 'pod-1'
    End
    It "treats incomplete or invalid membership as uncertain ($1, $2)"
      POD_NAME=pod-0
      COMPONENT_REPLICAS=$1
      [ "$1" != missing ] || unset COMPONENT_REPLICAS
      PEER_FQDNS=$2
      When call _any_peer_alive
      The status should be success
      The variable GALERA_PEER_OBSERVATION should equal uncertain
      The output should include "uncertain"
    End
  End

  It "probes each remote only once and does not confuse pod-1 with pod-10"
    POD_NAME=pod-1
    PEER_FQDNS=' POD-1.svc , pod-10.svc, ,POD-10.SVC,pod-1'
    When call _any_peer_alive quiet
    The status should be failure
    The variable GALERA_PEER_OBSERVATION should equal non-primary
    The contents of file "$TEST_DIR/calls" should equal probe
  End

  Describe "should_bootstrap()"
    It "refuses pod-0 crash recovery bootstrap when local grastate is not safe"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 7 0
      _any_peer_alive() {
        return 1
      }
      mariadbd() {
        printf "WSREP: Recovered position: 631a68d0-7697-11f1-923e-42be04dfa95f:7\n"
      }

      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
      The output should include "wsrep-recover: seqno=7"
      The contents of file "${DATA_DIR}/grastate.dat" should include "safe_to_bootstrap: 0"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
    End

    It "defers a safe-marked node when peer reachability is uncertain"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 1
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }

      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should include "peer reachability uncertain"
    End

    It "bootstraps the Galera-elected safe node after this PVC completed the prior graceful shutdown"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 1
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }

      When call should_bootstrap
      The status should be success
      The output should include "will bootstrap"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
    End

    It "does not let a prior graceful-shutdown marker override safe_to_bootstrap=0"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 0
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }

      When call should_bootstrap
      The status should be failure
      The output should not include "will bootstrap"
    End

    It "refuses pod-0 bootstrap on a hard-crash grastate (seqno=-1, safe_to_bootstrap=0)"
      # A running node killed by OOM/power-loss/SIGKILL leaves seqno=-1 but
      # safe_to_bootstrap=0 — indistinguishable from a fresh PVC by seqno
      # alone. pod-0 must NOT blind-bootstrap possibly-stale data; it defers
      # to the fail-closed crash-recovery path.
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate -1 0
      _any_peer_alive() {
        return 1
      }
      mariadbd() {
        printf "WSREP: Recovered position: 631a68d0-7697-11f1-923e-42be04dfa95f:44\n"
      }

      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
    End

    It "prevents non-pod-0 hard-crash (seqno=-1, safe_to_bootstrap=0) bootstrap"
      POD_NAME="mdb-galera-mariadb-1"
      write_grastate -1 0
      _any_peer_alive() {
        return 1
      }

      When call should_bootstrap
      The status should be failure
    End

    It "does not treat a malformed safe_to_bootstrap value as safe (anchored match)"
      # A torn/corrupt write leaving 'safe_to_bootstrap: 10' must NOT satisfy
      # the safe=1 guard via substring match; pod-0 defers rather than
      # bootstrapping possibly-stale data.
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 7 10
      _any_peer_alive() {
        return 1
      }
      mariadbd() {
        printf "WSREP: Recovered position: 631a68d0-7697-11f1-923e-42be04dfa95f:7\n"
      }

      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
    End
  End

  Describe "socketless mariadbd self-heal"
    It "self-heals when mariadbd runs without creating the local socket"
      When call socketless_self_heal_kills_mariadbd
      The status should be success
    End

    It "resets socketless self-heal once the MariaDB socket exists"
      When call socket_available_resets_socketless_counter
      The status should be success
    End

    It "keeps socketless self-heal threshold configurable"
      When call script_contains "GALERA_SOCKETLESS_MARIADBD_THRESHOLD"
      The status should be success
      The output should include "GALERA_SOCKETLESS_MARIADBD_THRESHOLD"
    End

    It "does not count socketless ticks while an SST is in progress"
      # H9: a joiner performing SST runs mariadbd without a SQL socket until
      # the transfer completes; the socketless killer must skip it, keyed on
      # the Galera SST marker (sst_in_progress) or a live wsrep_sst_ helper.
      When call script_contains "sst_in_progress"
      The status should be success
      The output should include "sst_in_progress"
    End

    It "gates the SST skip BEFORE the socketless-kill increment (source order)"
      # The sst_in_progress guard branch must precede the NO_SOCKET_COUNT
      # increment so an in-progress SST resets the counter instead of
      # accumulating toward a kill.
      When run sh -c '
        f="$(printf "%s/addons/mariadb/scripts/galera-start.sh" "'"${SHELLSPEC_CWD:?}"'")"
        sst=$(grep -n "^[[:space:]]*elif .*sst_in_progress" "$f" | head -1 | cut -d: -f1)
        inc=$(grep -n "NO_SOCKET_COUNT=\$((NO_SOCKET_COUNT + 1))" "$f" | head -1 | cut -d: -f1)
        if [ -n "$sst" ] && [ -n "$inc" ] && [ "$sst" -lt "$inc" ]; then echo OK; else echo "FAIL sst=$sst inc=$inc"; fi
      '
      The status should be success
      The output should equal "OK"
    End
  End

  Describe "_report_previous_prestop_outcome()"
    prepare_report() {
      report_file="$DATA_DIR/.galera-prestop-outcome"
      line="galera-prestop at=2026-01-01T00:00:00Z outcome=tail waited=0 size=3 index=2 status=Primary state=4"
      write_grastate 9 1
      touch "$DATA_DIR/.galera-shutting-down"
    }
    BeforeEach prepare_report

    report_and_capture() {
      _report_previous_prestop_outcome && _capture_prior_graceful_shutdown_evidence
    }

    It "prints only the first line and leaves the outcome for inspection"
      printf '%s\n%s\n' "$line" "another line" > "$report_file"
      When call report_and_capture
      The status should be success
      The output should equal "Galera previous preStop: $line"
      The contents of file "$report_file" should include "another line"
      The path "$DATA_DIR/.galera-bootstrap-pending" should be file
    End

    It "limits the previous outcome to the first 512 bytes"
      printf -v padded '%s%0512d' "$line" 0
      echo "$padded" > "$report_file"
      When call report_and_capture
      The status should be success
      The output should equal "Galera previous preStop: ${padded:0:512}"
      The path "$DATA_DIR/.galera-bootstrap-pending" should be file
    End

    Context "without a regular outcome file"
      Parameters
        missing
        symlink
      End
      It "skips a $1 and still captures the shutdown marker"
        if [[ $1 == symlink ]]; then
          echo "$line" > "$TEST_DIR/target"
          ln -s "$TEST_DIR/target" "$report_file"
        fi
        When call report_and_capture
        The status should be success
        The output should equal ""
        The path "$DATA_DIR/.galera-bootstrap-pending" should be file
      End
    End

    Context "with an unexpected or unreadable outcome"
      Parameters
        prefix
        control
        non-ASCII
        nul-in-prefix
        nul-in-body
        unreadable
      End
      It "reports only the ignored notice for $1 and continues startup"
        case "$1" in
          prefix) echo "unrecognized" > "$report_file" ;;
          control) printf '%s\tunexpected\n' "$line" > "$report_file" ;;
          non-ASCII) printf '%s\xc3\xa9\n' "$line" > "$report_file" ;;
          nul-in-prefix) printf 'galera-prest\000op at=X outcome=tail\n' > "$report_file" ;;
          nul-in-body) printf 'galera-prestop at=X outcome=ta\000il\n' > "$report_file" ;;
          unreadable) echo "$line" > "$report_file"; head() { return 1; } ;;
        esac
        When call report_and_capture
        The status should be success
        The output should equal "Galera previous preStop: ignored (unexpected content)"
        The error should equal ""
        The path "$report_file" should be file
        The path "$DATA_DIR/.galera-bootstrap-pending" should be file
      End
    End
  End

  It "exits on TERM while waiting for Primary without starting mariadbd"
    wait_and_stop() {
      "$BASH" -s -- "$(script_file)" <<'SUPERVISOR'
__SOURCED__=1 source "$1"
GALERA_PRIMARY_PEER_WAIT_SECONDS=6
setup_data_dir() { :; }
should_bootstrap() { return 1; }
_any_peer_alive() { return 1; }
_run_mariadbd() { : > "$DATA_DIR/started"; }
sleep() {
  # Outside PID 1 even an unhandled TERM can produce status 143.
  trap -p TERM
  "$BASH" -c 'kill -TERM "$PPID"'
}
main
SUPERVISOR
    }
    When run wait_and_stop
    The status should eq 143
    The output should include "Waiting for bootstrap node"
    The output should include "exit 143"
    The path "$DATA_DIR/started" should not be exist
  End

  Describe "PID 1 supervisor"
    # Run the fixture in a separate bash so $$ and $PPID are the actual child
    # and supervisor, including on macOS where /proc is unavailable.
    setup_child() {
      unset -f sleep
      : > "$GALERA_STOP_FLAG"
      cat > "$TEST_DIR/child" <<'CHILD'
[ "$1" = mariadbd ] && [ ! -e "$GALERA_STOP_FLAG" ] || exit 90
case "$2" in
  0|3) exit "$2" ;;
  killed) kill -KILL "$$" ;;
esac
comm="$GALERA_PROC_ROOT/$$/comm"
mkdir -p "$GALERA_PROC_ROOT/$$"
stop() {
  [ "$(cat "$comm")" = mariadbd ] || exit 91
  [ -f "$GALERA_STOP_FLAG" ] || exit 92
  if [ "$2" = repeated ]; then kill -TERM "$PPID"; fi
  sleep 0.2
  kill -0 "$PPID" || exit 93
  echo stopped
  exit 7
}
trap 'stop "$@"' TERM
if [ "$2" = initializing ]; then
  echo bash > "$comm"
  kill -TERM "$PPID"
  sleep 0.2
  [ -f "$GALERA_STOP_FLAG" ] || exit 94
  echo mariadbd > "$comm"
else
  echo mariadbd > "$comm"
  kill -TERM "$PPID"
fi
# Bound failure if forwarding is lost.
for ((i=0; i<100; i++)); do sleep 0.05; done
exit 95
CHILD
      docker-entrypoint.sh() { exec bash "$TEST_DIR/child" "$@"; }
    }
    BeforeEach setup_child

    Context "normal exit"
      Parameters
        0
        3
      End
      It "returns the child's exit status $1 and removes the stale stop flag"
        When run _run_mariadbd "$1"
        The status should eq "$1"
        The path "$GALERA_STOP_FLAG" should not be exist
      End
    End

    It "returns 137 after SIGKILL"
      run_killed() { _run_mariadbd killed 2>/dev/null; }
      When run run_killed
      The status should eq 137
    End

    Context "shutdown signals"
      Parameters
        running
        initializing
        repeated
      End
      It "forwards TERM once after exec and waits through delayed shutdown ($1)"
        kill() {
          if [ "$1" = -TERM ]; then echo TERM >> "$TEST_DIR/signals"; fi
          command kill "$@"
        }
        When run _run_mariadbd "$1"
        The status should eq 7
        The output should equal "stopped"
        The contents of file "$TEST_DIR/signals" should equal "TERM"
        The path "$GALERA_STOP_FLAG" should be exist
      End
    End
  End

  Describe "socketless restart safeguards"
    setup_socketless() {
      : > "$TEST_DIR/signals"
      : > "$TEST_DIR/checks"
      _mariadbd_pids() { echo 4242; }
      pgrep() { [ "$*" = "-f wsrep_sst_" ] && [ -f "$TEST_DIR/sst-process" ]; }
      kill() { echo "$*" >> "$TEST_DIR/signals"; }
      sleep() { :; }
      gosu() {
        [ "$*" = "mysql ls -l $GALERA_PROC_ROOT/4242/fd" ] || return 1
        echo check >> "$TEST_DIR/checks"
        case "$fixture" in
          failure) return 1 ;;
          empty) echo 'total 0' ;;
          ibdata1|ib_logfile0) echo "3 -> $DATA_DIR/$fixture"; echo '4 -> /dev/null' ;;
          *) echo '3 -> /dev/null' ;;
        esac
      }
    }
    BeforeEach setup_socketless

    It "clears a stale SST marker before the watcher and allows socketless self-heal"
      start_then_heal() {
        : > "$DATA_DIR/sst_in_progress"
        setup_data_dir() { :; }
        # Stop main before it forks the watcher or calls should_bootstrap.
        remove_stale_galera_sst_auth() { return 1; }
        ( main ) && return 1
        _restart_mariadbd_for_self_heal "mariadbd running without socket" socketless
      }
      When call start_then_heal
      The status should be success
      The path "$DATA_DIR/sst_in_progress" should not be exist
      The output should include "SIGKILL"
      The contents of file "$TEST_DIR/checks" should equal "$(printf 'check\ncheck')"
      The contents of file "$TEST_DIR/signals" should equal "-KILL 4242"
    End

    It "kills a TERM-immune child directly after two closed checks"
      run_socketless() {
        local child rc=0
        (trap '' TERM; : > "$TEST_DIR/ready"; exec sleep 5) &
        child=$!
        while [ ! -f "$TEST_DIR/ready" ]; do
          command kill -0 "$child" 2>/dev/null || return 1
          command sleep 0.01
        done
        _mariadbd_pids() { echo "$child"; }
        gosu() {
          [ "$*" = "mysql ls -l $GALERA_PROC_ROOT/$child/fd" ] || return 1
          printf x >> "$TEST_DIR/checks"
          echo '3 -> /dev/null'
        }
        kill() {
          echo "$1" >> "$TEST_DIR/signals"
          [ "$2" = "$child" ] && command kill "$1" "$child"
        }
        _restart_mariadbd_for_self_heal stalled socketless
        wait "$child" 2>/dev/null || rc=$?
        return "$rc"
      }
      When call run_socketless
      The status should eq 137
      The output should include "SIGKILL"
      The contents of file "$TEST_DIR/signals" should equal "-KILL"
      The contents of file "$TEST_DIR/checks" should equal "xx"
    End

    Context "open InnoDB files"
      Parameters
        ibdata1
        ib_logfile0
      End
      It "skips recovery with $1 open"
        fixture="$1"
        When call _restart_mariadbd_for_self_heal stalled socketless
        The status should be success
        The output should include "opened"
        The contents of file "$TEST_DIR/signals" should equal ""
      End
    End

    Context "unreadable descriptors"
      Parameters
        failure
        empty
      End
      It "warns and skips unreadable fd listings ($1)"
        fixture="$1"
        When call _restart_mariadbd_for_self_heal stalled socketless
        The status should be success
        The output should include "WARNING"
        The contents of file "$TEST_DIR/signals" should equal ""
      End
    End

    Context "concurrent startup or shutdown"
      Parameters
        socket
        sst-file
        sst-process
        preStop
        stop
      End
      It "rechecks $1 after the first fd inspection"
        change="$1"
        _innodb_state() {
          echo check >> "$TEST_DIR/checks"
          case "$change" in
            socket) python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK" ;;
            sst-file) : > "$DATA_DIR/sst_in_progress" ;;
            sst-process) : > "$TEST_DIR/sst-process" ;;
            preStop) : > "$DATA_DIR/.galera-shutting-down" ;;
            stop) : > "$GALERA_STOP_FLAG" ;;
          esac
          echo closed
        }
        When call _restart_mariadbd_for_self_heal stalled socketless
        The status should be success
        The contents of file "$TEST_DIR/checks" should equal "check"
        The contents of file "$TEST_DIR/signals" should equal ""
      End
    End

    Context "second InnoDB check"
      Parameters
        opened opened
        unknown WARNING
      End
      It "protects the entire PID set when the second pass finds $1"
        second="$1"
        _mariadbd_pids() { echo "4242 4243"; }
        _innodb_state() {
          printf "%s " "$1" >> "$TEST_DIR/checks"
          if [ "$1" = 4243 ] && [ -f "$TEST_DIR/checked" ]; then
            echo "$second"
          else
            if [ "$1" = 4243 ]; then : > "$TEST_DIR/checked"; fi
            echo closed
          fi
        }
        When call _restart_mariadbd_for_self_heal stalled socketless
        The status should be success
        The output should include "$2"
        The contents of file "$TEST_DIR/checks" should equal "4242 4243 4242 4243 "
        The contents of file "$TEST_DIR/signals" should equal ""
      End
    End

    It "checks the stop flag again immediately after the second inspection"
      _innodb_state() {
        if [ -f "$TEST_DIR/checked" ]; then : > "$GALERA_STOP_FLAG"; fi
        : > "$TEST_DIR/checked"
        echo closed
      }
      When call _restart_mariadbd_for_self_heal stalled socketless
      The status should be success
      The path "$GALERA_STOP_FLAG" should be exist
      The contents of file "$TEST_DIR/signals" should equal ""
    End
  End

  Describe "graceful-shutdown self-heal guard"
    # Behavioral test: with the shutdown marker present the self-heal helper
    # must NOT kill mariadbd (0 kills); without it, it must kill (>=1). Stub the
    # pid lookup and the actual signal so we count kill attempts.
    setup_guard() {
      GUARD_DIR="$(mktemp -d)"
      export DATA_DIR="${GUARD_DIR}"
      KILL_COUNT_FILE="${GUARD_DIR}/kills"
      : > "${KILL_COUNT_FILE}"
      _mariadbd_pids() { echo 4242; }
      kill() {
        if [ "$1" != -0 ]; then echo "$1" >> "$KILL_COUNT_FILE"; fi
      }
      sleep() { :; }
    }
    cleanup_guard() { rm -rf "${GUARD_DIR}"; unset DATA_DIR; }
    BeforeEach setup_guard
    AfterEach cleanup_guard

    It "does not kill mariadbd while a graceful shutdown is in progress"
      touch "${DATA_DIR}/.galera-shutting-down"

      When call _restart_mariadbd_for_self_heal "test-reason"
      The status should be success
      The output should include "graceful shutdown in progress"
      The contents of file "${KILL_COUNT_FILE}" should equal ""
    End

    It "escalates after 60 seconds when there is no shutdown marker"
      simulated_seconds=0
      sleep() { simulated_seconds=$((simulated_seconds + $1)); }
      When call _restart_mariadbd_for_self_heal "test-reason"
      The status should be success
      The output should include "SIGTERM"
      The variable simulated_seconds should eq 60
      The contents of file "$KILL_COUNT_FILE" should equal "$(printf '%s\n' -TERM -KILL)"
    End

    It "allows an eight-second shutdown and returns as soon as the process exits"
      simulated_seconds=0
      sleep() { simulated_seconds=$((simulated_seconds + $1)); }
      kill() {
        if [ "$1" = -0 ]; then [ "$simulated_seconds" -lt 8 ]; return; fi
        echo "$1" >> "$KILL_COUNT_FILE"
      }
      When call _restart_mariadbd_for_self_heal non-primary
      The status should be success
      The output should include "SIGTERM"
      The variable simulated_seconds should eq 8
      The contents of file "$KILL_COUNT_FILE" should equal "-TERM"
    End

    Context "shutdown during grace"
      Parameters
        preStop
        stop
      End
      It "respects $1 starting during the TERM grace period"
        GALERA_SELF_HEAL_TERM_GRACE_SECONDS=2
        simulated_seconds=0
        marker="$GALERA_STOP_FLAG"
        if [ "$1" = preStop ]; then marker="$DATA_DIR/.galera-shutting-down"; fi
        sleep() { simulated_seconds=$((simulated_seconds + $1)); : > "$marker"; }
        When call _restart_mariadbd_for_self_heal non-primary
        The status should be success
        The output should include "SIGTERM"
        The variable simulated_seconds should eq 2
        The contents of file "$KILL_COUNT_FILE" should equal "-TERM"
      End
    End

    It "skips self-healing when PID 1 has received a stop request"
      : > "$GALERA_STOP_FLAG"
      When call _restart_mariadbd_for_self_heal non-primary
      The status should be success
      The output should include "graceful shutdown in progress"
      The contents of file "$KILL_COUNT_FILE" should equal ""
    End

    It "clears stale role/synced markers without consuming shutdown evidence"
      touch "${DATA_DIR}/.galera-synced"
      touch "${DATA_DIR}/.galera-role"
      touch "${DATA_DIR}/.galera-bootstrap-pending"

      When call _clear_stale_markers_on_start
      The status should be success
      The path "${DATA_DIR}/.galera-synced" should not be exist
      The path "${DATA_DIR}/.galera-role" should not be exist
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
    End

  End

  Describe "capture on a clean disk"
    Parameters
      yes absent direct fresh
      yes direct direct same
      yes advanced verify checked
      yes checked verify same
      yes revoked verify checked
      yes other verify current
      yes ahead verify current
      yes initial verify current
      yes empty verify current
      yes link verify current
      no absent none same
      no empty revoked same
      no link revoked same
      no duplicate revoked same
      no delimiter revoked same
      no unknown revoked same
      no missing revoked same
      no zero revoked same
      no other revoked same
      no ahead revoked same
      no revoked revoked same
      no initial-revoked revoked same
      no direct direct same
      no advanced verify same
      no checked verify same
      no initial verify same
    End
    It "classifies shutdown=$1 pending=$2 as $3 and persists $4"
      write_grastate 9 1
      [ "$1" != yes ] || touch "$shutdown"
      case "$2" in
        direct) record 9 0 0 > "$pending" ;;
        advanced) record 8 0 0 > "$pending" ;;
        checked) record 8 1 0 > "$pending" ;;
        revoked) record 8 0 1 > "$pending" ;;
        other) record 9 0 0 "$other" > "$pending" ;;
        ahead) record 10 0 0 > "$pending" ;;
        initial) initial 0 > "$pending" ;;
        initial-revoked) initial 1 > "$pending" ;;
        empty) touch "$pending" ;;
        link) record 9 0 0 > "$TEST_DIR/target"; ln -s "$TEST_DIR/target" "$pending" ;;
        delimiter) record 9 0 0 | sed 's/version=1/version=1=/' > "$pending" ;;
        duplicate) { record 9 0 0; echo version=1; } > "$pending" ;;
        unknown) { record 9 0 0; echo bogus=1; } > "$pending" ;;
        missing) echo version=1 > "$pending" ;;
        zero) record 9 0 0 "$zero" > "$pending" ;;
      esac
      case "$4" in
        fresh) expected=$(record 9 0 0) ;;
        checked) expected=$(record 8 1 0) ;;
        current) expected=$(record 9 1 0) ;;
        same) expected=$(cat "$pending" 2>/dev/null || :) ;;
      esac
      legacy=0
      [ "$3" != direct ] || legacy=1
      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_BOOTSTRAP_CATEGORY should equal "$3"
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "$legacy"
      The path "$shutdown" should not be exist
      if [ "$3" = none ]; then
        The path "$pending" should not be exist
      else
        The contents of file "$pending" should equal "$expected"
      fi
      if [ "$2" = link ]; then
        The contents of file "$TEST_DIR/target" should equal "$(record 9 0 0)"
      fi
    End
  End

  Describe "initialized but unclean"
    Parameters:value unsafe crash missing broken zero malformed leading duplicate
    It "retains and revokes the previous record ($1)"
      case "$1" in
        unsafe) write_grastate 9 0 ;;
        crash) write_grastate -1 1 ;;
        missing) mkdir "$DATA_DIR/mysql" ;;
        broken) ln -s missing "$DATA_DIR/grastate.dat" ;;
        zero) uuid=$zero; write_grastate 9 1 ;;
        malformed) write_grastate 9 10 ;;
        leading) write_grastate 9 1; sed 's/^safe/ safe/' "$DATA_DIR/grastate.dat" > "$TEST_DIR/bad"; mv "$TEST_DIR/bad" "$DATA_DIR/grastate.dat" ;;
        duplicate) write_grastate -1 1; echo "seqno: 9" >> "$DATA_DIR/grastate.dat" ;;
      esac
      initial 0 > "$pending"
      touch "$shutdown"
      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_BOOTSTRAP_CATEGORY should equal none
      The contents of file "$pending" should equal "$(initial 1)"
      The path "$shutdown" should not be exist
    End
  End

  Describe "interrupted capture"
    Parameters
      new direct
      duplicate direct
      previous verify
    End
    It "can repeat capture after shutdown removal failed ($1)"
      write_grastate 9 1
      touch "$shutdown"
      case "$1" in
        duplicate) record 9 0 0 > "$pending" ;;
        previous) record 8 0 1 > "$pending" ;;
      esac
      replay() {
        ( rm() { return 1; }; _capture_prior_graceful_shutdown_evidence ) && return 1
        [ -f "$shutdown" ] && [ -s "$pending" ] || return 1
        _capture_prior_graceful_shutdown_evidence
      }
      When call replay
      The status should be success
      The stderr should include "failed"
      The variable GALERA_BOOTSTRAP_CATEGORY should equal "$2"
      The path "$shutdown" should not be exist
    End
    It "does not consume shutdown evidence on a failed replacement ($1)"
      write_grastate 9 1
      touch "$shutdown"
      [ "$1" = new ] || record 8 0 1 > "$pending"
      mv() { return 1; }
      When call _capture_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "failed"
      The path "$shutdown" should be exist
    End
  End

  It "preserves protection across demotion, rejoin and another partial shutdown"
    COMPONENT_REPLICAS=3
    PEER_FQDNS=pod-1,pod-2
    POD_NAME=pod-0
    write_grastate 8 1
    touch "$shutdown"
    mariadb() { printf 'wsrep_cluster_size\t2\n'; }
    partial_restart() {
      first_status=uncertain
      restart || return 1
      _advance_bootstrap_pending_in_watcher 2 Primary || return 1
      grep -qx revoked=1 "$pending" || return 1
      write_grastate 9 0
      touch "$shutdown"
      first_status=Primary
      restart && return 1
      [ -z "${GALERA_BOOTSTRAP_DEFER_REASON:-}" ] && grep -qx revoked=1 "$pending" || return 1
      write_grastate 9 1
      touch "$shutdown"
      first_status=uncertain
      restart && return 1
      [ "$GALERA_BOOTSTRAP_CATEGORY" = verify ] && [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ] || return 1
      first_status=non-Primary
      restart
    }
    When call partial_restart
    The status should be success
    The output should include "Galera bootstrap refused:"
    The contents of file "$pending" should equal "$(record 8 1 0)"
    The contents of file "$TEST_DIR/calls" should include recovery
  End

  Describe "crash fencing"
    Parameters:matrix
      pod-0 pod-1
      uncertain non-Primary
      absent shutdown pending
    End
    It "blocks -1/1 on $1 with $2 peers and $3 evidence"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      first_status=$2
      write_grastate -1 1
      case "$3" in
        shutdown) touch "$shutdown" ;;
        pending) record 9 0 0 > "$pending" ;;
      esac
      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused: reason=sole Primary crashed; durable position unproven uuid=$uuid seqno=-1 stb=1"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should include "sole Primary crashed"
    End
  End

  Describe "clean first election"
    Parameters:value pod-0 pod-1
    It "allows $1 to retry before becoming Primary despite stopped peers"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      write_grastate 9 1
      touch "$shutdown"
      first_status=uncertain
      retries() { restart && restart && restart && restart; }
      When call retries
      The status should be success
      The output should include "will bootstrap"
      The contents of file "$pending" should equal "$(record 9 0 0)"
      The path "$TEST_DIR/calls" should not be exist
    End
  End

  It "retries failed initialization only while the disk remains uninitialized"
    POD_NAME=pod-0
    mkdir -p "$DATA_DIR/log" "$DATA_DIR/binlog" "$DATA_DIR/tmp"
    empty_retry() {
      restart && [ "$(cat "$pending")" = "$(initial 0)" ] || return 1
      touch "$shutdown"
      _capture_prior_graceful_shutdown_evidence || return 1
      [ "$GALERA_BOOTSTRAP_CATEGORY" = none ] && [ ! -e "$pending" ] && [ ! -e "$shutdown" ] && should_bootstrap
    }
    When call empty_retry
    The status should be success
    The output should include "will bootstrap"
    The contents of file "$pending" should equal "$(initial 0)"
    The path "$TEST_DIR/calls" should not be exist
  End

  It "refuses initialization when the initial record cannot be persisted"
    POD_NAME=pod-0
    mv() { return 1; }
    When call should_bootstrap
    The status should be failure
    The stderr should include failed
    The output should include "Galera bootstrap refused:"
    The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
  End

  Describe "suspend before probing"
    Parameters:matrix
      pod-0 pod-1
      interrupted joined
    End
    It "fences $1 before the first probe even if the process exits ($2)"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      write_grastate 9 1
      record 9 0 0 > "$pending"
      _fsync_path() {
        case "$1" in
          "$pending") [ ! -s "$1" ] && echo empty ;;
          "$pending.tmp.$$") grep -qx revoked=1 "$1" && echo temp ;;
          "$DATA_DIR") grep -qx revoked=1 "$pending" && echo dir ;;
        esac >> "$TEST_DIR/order"
      }
      transition() {
        (
          _any_peer_alive() {
            echo probe >> "$TEST_DIR/order"
            [ "$mode" != interrupted ] || exit 42
            GALERA_PEER_OBSERVATION=primary
          }
          restart && exit 2
          [ -z "${GALERA_BOOTSTRAP_DEFER_REASON:-}" ] || exit 3
        )
        rc=$?
        [ "$mode:$rc" = interrupted:42 ] || [ "$mode:$rc" = joined:0 ] || return 1
        first_status=uncertain
        restart && return 1
        [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ] || return 1
        first_status=non-Primary
        restart && return 1
        [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ]
      }
      mode=$2
      When call transition
      The status should be success
      The output should include "Galera bootstrap refused:"
      The contents of file "$TEST_DIR/order" should equal "$(printf 'empty\ntemp\ndir\nprobe')"
      The contents of file "$pending" should equal "$(record 9 0 1)"
    End
  End

  Describe "persistence barriers"
    Parameters:value truncate original tmp-write tmp-sync rename directory restore verify-restore
    It "fails closed on $1 failure and preserves the expected on-disk fence"
      write_grastate 9 1
      record 9 0 0 > "$pending"
      fault=$1
      [ "$fault" != verify-restore ] || record 9 1 0 > "$pending"
      _fsync_path() {
        case "$fault:$1" in
          "original:$pending"|"tmp-sync:$pending.tmp.$$"|"directory:$DATA_DIR") return 1 ;;
          "restore:$pending.tmp.$$"|"verify-restore:$pending.tmp.$$") ! grep -qx revoked=0 "$1" ;;
          *) return 0 ;;
        esac
      }
      mv() { [ "$fault" != rename ] && command mv "$@"; }
      _any_peer_alive() {
        touch "$TEST_DIR/probed"
        [ "$fault" != verify-restore ] || return 1
        GALERA_PEER_OBSERVATION=uncertain
      }
      fail_write() {
        _capture_prior_graceful_shutdown_evidence || return 1
        case "$fault" in
          truncate) set -C ;; # Reject truncating an existing regular file.
          tmp-write) mkdir "$pending.tmp.$$" ;;
        esac
        should_bootstrap && return 1
        set +C
        [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ] || return 1
        if [[ $fault = *restore ]]; then
          [ -f "$TEST_DIR/probed" ] && grep -qx revoked=1 "$pending"
          return
        fi
        [ ! -e "$TEST_DIR/probed" ] || return 1
        [ "$fault" != truncate ] || return 0
        if [ "$fault" = directory ]; then
          grep -qx revoked=1 "$pending" || return 1
        else
          [ -f "$pending" ] && [ ! -s "$pending" ] || return 1
        fi
        restart && return 1
        [ "$GALERA_BOOTSTRAP_CATEGORY" = revoked ] && [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ]
      }
      When call fail_write
      The status should be success
      The output should include "Galera bootstrap refused:"
      The stderr should include "failed"
    End
  End

  Describe "directory sync after publishing a grant"
    Parameters:value direct uncertain recovery recheck verify none rollback-failure
    It "fences $1 across a restart if the renamed grant cannot be synced"
      write_grastate 9 1
      scenario=$1
      case "$scenario" in
        direct) record 9 0 0 > "$pending" ;;
        none) ;;
        *) record 9 1 0 > "$pending" ;;
      esac
      case "$scenario" in
        uncertain) first_status=uncertain ;;
        recovery) recover_rc=124 ;;
        recheck) last_status=uncertain ;;
      esac
      sync_failed=0
      _fsync_path() {
        if [ "$1" = "$DATA_DIR" ] && grep -qx revoked=0 "$pending"; then
          sync_failed=1
          return 1
        fi
        if [ "$scenario" = rollback-failure ] && [ "$sync_failed" = 1 ] && [ "$1" = "$pending.tmp.$$" ]; then
          return 1
        fi
        return 0
      }
      failed_grant() {
        restart && return 1
        [ "$sync_failed" = 1 ] && [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ] || return 1
        if [ "$scenario" = rollback-failure ]; then
          [ -f "$pending" ] && [ ! -s "$pending" ] || return 1
        else
          grep -qx revoked=1 "$pending" || return 1
        fi
        # The next container has working storage and all peers are non-Primary.
        _fsync_path() { :; }
        unset first_status last_status recover_rc
        restart && return 1
        [ "$GALERA_BOOTSTRAP_CATEGORY" = revoked ] && [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ]
      }
      When call failed_grant
      The status should be success
      The output should include "Galera bootstrap refused:"
      The stderr should include "failed"
    End
  End

  It "replays a first election when capture fails before consuming the shutdown marker"
    write_grastate 9 1
    touch "$shutdown"
    replay_capture() {
      ( _fsync_path() { [ "$1" != "$DATA_DIR" ]; }; _capture_prior_graceful_shutdown_evidence ) && return 1
      [ -f "$shutdown" ] && _capture_prior_graceful_shutdown_evidence
    }
    When call replay_capture
    The status should be success
    The stderr should include "failed"
    The variable GALERA_BOOTSTRAP_CATEGORY should equal direct
    The contents of file "$pending" should equal "$(record 9 0 0)"
    The path "$shutdown" should not be exist
  End

  Describe "verification required by prior bootstrap"
    Parameters:matrix
      pod-0 pod-1
      advanced checked initial initial-shutdown
    End
    It "defers $1 with $2 on uncertain peers, then verifies when they answer"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      write_grastate 9 1
      case "$2" in
        advanced) record 8 0 0 > "$pending" ;;
        checked) record 9 1 0 > "$pending" ;;
        initial) initial 0 > "$pending" ;;
        initial-shutdown) initial 0 > "$pending"; touch "$shutdown" ;;
      esac
      retry_verified() {
        first_status=uncertain
        restart && return 1
        [ "$GALERA_BOOTSTRAP_CATEGORY" = verify ] && [ -n "$GALERA_BOOTSTRAP_DEFER_REASON" ] &&
          [ ! -f "$TEST_DIR/calls" ] && grep -qx revoked=0 "$pending" || return 1
        first_status=non-Primary
        restart
      }
      When call retry_verified
      The status should be success
      The output should include "Galera bootstrap refused:"
      The contents of file "$pending" should include revoked=0
      The contents of file "$TEST_DIR/calls" should include recovery
      The contents of file "$TEST_DIR/calls" should include recheck
    End
  End

  Describe "verified election"
    Parameters:matrix
      pod-0 pod-1
      verify none
      8 9
    End
    It "allows $1 with $2 and peer position $3, leaving verification evidence"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      write_grastate 9 1
      committed=$3
      recovery=$(printf 'Recovered position: %s:1\nWSREP: Recovered position: %s:9,0-1-42\n' "$other" "$uuid")
      [ "$2" = none ] || record 9 1 0 > "$pending"
      When call should_bootstrap
      The status should be success
      The output should include "will bootstrap"
      The contents of file "$pending" should equal "$(record 9 1 0)"
      The contents of file "$TEST_DIR/calls" should equal "$(printf 'probe\nrecovery\nrecheck')"
    End
  End

  Describe "recheck immediately after recovery"
    Parameters:matrix
      verify none
      primary uncertain ahead different zero missing negative incomplete initial-incomplete
    End
    It "blocks $1 on $2 and distinguishes permanent revocation from retry"
      write_grastate 9 1
      [ "$1" = none ] || record 9 1 0 > "$pending"
      case "$2" in
        primary) last_status=Primary ;;
        uncertain) last_status=uncertain ;;
        ahead) committed=10 ;;
        different) peer_uuid=$other ;;
        zero) peer_uuid=$zero ;;
        missing) committed="" ;;
        negative) committed=-1 ;;
        incomplete) _any_peer_alive() { COMPONENT_REPLICAS=3; return 1; } ;;
        initial-incomplete) COMPONENT_REPLICAS=3 ;;
      esac
      When call should_bootstrap
      The status should be failure
      if [ "$2" = primary ]; then
        The output should include "join"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
      else
        The output should include "Galera bootstrap refused:"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
      fi
      if [ "$1" = none ]; then
        The path "$pending" should not be exist
      else
        case "$2" in
          primary|ahead|different)
            The contents of file "$pending" should include revoked=1
            ;;
          *)
            The contents of file "$pending" should include revoked=0
            ;;
        esac
      fi
    End
  End

  Describe "recovery failure"
    Parameters:matrix
      pod-0 pod-1
      uuid lower higher blank failed 124 137
    End
    It "refuses $1 when recovery reports $2 and keeps the retry record"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      write_grastate 9 1
      record 9 1 0 > "$pending"
      case "$2" in
        uuid) recovery="Recovered position: $other:9" ;;
        lower) recovery="Recovered position: $uuid:8" ;;
        higher) recovery="Recovered position: $uuid:10" ;;
        blank) recovery="" ;;
        failed) recover_rc=1 ;;
        *) recover_rc=$2 ;;
      esac
      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
      The contents of file "$pending" should equal "$(record 9 1 0)"
      The contents of file "$TEST_DIR/calls" should not include recheck
    End
  End

  It "checks recovery again after a markerless election and partial shutdown"
    write_grastate 9 1
    second_shutdown() {
      restart && [ "$(cat "$pending")" = "$(record 9 1 0)" ] || return 2
      touch "$shutdown"
      recovery="Recovered position: $uuid:8"
      restart
    }
    When call second_shutdown
    The status should eq 1
    The output should include "Galera bootstrap refused:"
    The variable GALERA_BOOTSTRAP_CATEGORY should equal verify
    The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
  End

  Describe "non-retryable evidence"
    Parameters:matrix
      pod-0 pod-1
      uncertain non-Primary
      empty revoked
    End
    It "refuses $1 with $2 and $3 evidence"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      first_status=$2
      write_grastate 9 1
      touch "$pending"
      [ "$3" = empty ] || record 9 0 1 > "$pending"
      When call should_bootstrap
      The status should be failure
      The output should include "Galera bootstrap refused:"
      The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
    End
  End

  Describe "main on pod-1"
    Parameters:value crash uncertain revoked mismatch wait direct
    It "selects exit, wait or bootstrap for $1"
      write_grastate 9 1
      case "$1" in
        crash) write_grastate -1 1 ;;
        uncertain) record 9 1 0 > "$pending"; first_status=uncertain ;;
        revoked) record 9 1 1 > "$pending" ;;
        mismatch) record 9 1 0 > "$pending"; recovery="" ;;
        wait) write_grastate 9 0 ;;
        direct) touch "$shutdown" ;;
      esac
      setup_data_dir() { :; }
      _start_galera_watcher() { :; }
      _wait_for_primary_peer() { echo waiting; }
      exec() { echo "entrypoint $*"; }
      When run main
      if [ "$1" = direct ]; then
        The status should be success
        The output should include "entrypoint docker-entrypoint.sh mariadbd"
        The output should include "--wsrep-new-cluster"
        The output should not include waiting
      elif [ "$1" = wait ]; then
        The status should be success
        The output should include waiting
        The output should not include "--wsrep-new-cluster"
      else
        The status should eq 1
        The output should include "Galera bootstrap refused:"
        The output should not include waiting
        The output should not include entrypoint
      fi
    End
  End

  Describe "watcher convergence"
    watcher_setup() {
      COMPONENT_REPLICAS=3
      PEER_FQDNS=pod-1,pod-2
      SOCK="$TEST_DIR/socket"
      size=3
      state=4
      status=Primary
      record 9 0 0 > "$pending"
    }
    BeforeEach watcher_setup

    mariadb() {
      echo local >> "$TEST_DIR/calls"
      local conf=5 current=$size
      case "$*" in
        *wsrep_local_state*)
          [ "$scenario" != changed-view ] || conf=6
          [ "$scenario" != shrunk ] || current=2 ;;
        *) [ "$scenario" != unset-view ] || conf=18446744073709551615 ;;
      esac
      [ "$scenario" != sql-error ] || return 1
      printf 'wsrep_cluster_size\t%s\nwsrep_cluster_conf_id\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_local_state\t4\nwsrep_cluster_status\tPrimary\n' "$current" "$conf" "$uuid"
    }
    timeout() {
      [ "$1" = 3 ] && [ "$2" = mariadb ] || return 1
      echo peer >> "$TEST_DIR/calls"
      local remote_state=4 remote_status=Primary remote_uuid=$uuid conf=5
      case "$scenario" in
        joining) remote_state=2 ;;
        partition) remote_status=non-Primary ;;
        different) remote_uuid=$other ;;
        alternate) conf=6 ;;
        stalled) return 124 ;;
      esac
      printf 'wsrep_cluster_conf_id\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_local_state\t%s\nwsrep_cluster_status\t%s\n' \
        "$conf" "$remote_uuid" "$remote_state" "$remote_status"
    }
    tick() {
      _advance_bootstrap_pending_in_watcher "$state" "$status" || return 1
    }

    Context "no evidence of a join"
      Parameters:value absent secondary single one-replica sql-error
      It "does not revoke on $1"
        scenario=$1
        case "$1" in
          absent) rm "$pending" ;;
          secondary) status=non-Primary ;;
          single) size=1 ;;
          one-replica) size=1; COMPONENT_REPLICAS=1 ;;
        esac
        When call tick
        The status should be success
        if [ "$1" = absent ] || [ "$1" = secondary ]; then
          The path "$TEST_DIR/calls" should not be exist
        fi
        if [ "$1" != absent ]; then
          The contents of file "$pending" should equal "$(record 9 0 0)"
        fi
      End
    End

    Context "no proof of full convergence"
      Parameters:value donor partial initial joining partition different alternate changed-view shrunk stalled incomplete unset-view
      It "revokes but never cleans on $1"
        scenario=$1
        case "$1" in
          donor) size=2; state=2 ;;
          partial) size=2 ;;
          initial) size=2; initial 0 > "$pending" ;;
          incomplete) PEER_FQDNS=pod-1,POD-1 ;;
        esac
        When call tick
        The status should be success
        The contents of file "$pending" should include revoked=1
        case "$1" in
          donor|partial|initial|incomplete|unset-view)
            The contents of file "$TEST_DIR/calls" should not include peer
            ;;
          stalled)
            The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer')"
            ;;
        esac
      End
    End

    Context "same-view convergence"
      Parameters:value regular initial legacy
      It "cleans $1 only after a final local recheck and syncs the directory"
        scenario=$1
        case "$1" in
          initial) initial 0 > "$pending" ;;
          legacy) : > "$pending" ;;
        esac
        _fsync_path() {
          if [ "$1" = "$DATA_DIR" ] && [ ! -e "$pending" ]; then echo synced >> "$TEST_DIR/calls"; fi
        }
        When call tick
        The status should be success
        The path "$pending" should not be exist
        The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\npeer\nlocal\nsynced')"
      End
    End

    Context "directory sync after unlink"
      Parameters:value regular initial legacy rollback-failure
      It "restores a fence for $1 and repeats the full view check before deleting again"
        scenario=$1
        case "$scenario" in
          initial) initial 0 > "$pending"; expected=$(initial 1) ;;
          legacy) : > "$pending"; expected="" ;;
          rollback-failure) expected="" ;;
          regular) record 8 1 0 > "$pending"; expected=$(record 8 1 1) ;;
        esac
        deletions=0
        _fsync_path() {
          if [ "$1" = "$DATA_DIR" ] && [ ! -e "$pending" ]; then
            deletions=$((deletions + 1))
            echo "delete-$deletions" >> "$TEST_DIR/calls"
            [ "$deletions" -gt 1 ] || return 1
          elif [ "$scenario" = rollback-failure ] && [ "$deletions" = 1 ] && [ "$1" = "$pending.tmp.$$" ]; then
            return 1
          fi
          return 0
        }
        two_ticks() {
          tick && return 1
          [ "$deletions" = 1 ] && [ -f "$pending" ] && [ "$(cat "$pending")" = "$expected" ] || return 1
          tick
        }
        scan=$(printf 'local\nlocal\npeer\npeer\nlocal')
        When call two_ticks
        The status should be success
        The stderr should include "failed"
        The path "$pending" should not be exist
        The contents of file "$TEST_DIR/calls" should equal "$(printf '%s\ndelete-1\n%s\ndelete-2' "$scan" "$scan")"
      End
    End

    It "keeps the fence on cleanup failure for the next tick"
      scenario=regular
      rm() { return 1; }
      When call tick
      The status should be failure
      The stderr should include failed
      The contents of file "$pending" should include revoked=1
    End
  End

  It "captures before watcher launch and checks eligibility before either exec"
    ordered() {
      awk '
        /^main\(\)/ { main = NR }
        main && /^  _capture_prior_graceful_shutdown_evidence/ { capture = NR }
        main && /^  _start_galera_watcher/ { watcher = NR }
        main && /if should_bootstrap/ { election = NR }
        /^[[:space:]]*_run_mariadbd / { if (!first) first = NR; last = NR }
        /if .*CLUSTER_STATUS.* = "Primary"/ { primary = NR }
        /_advance_bootstrap_pending_in_watcher "/ { advance = NR }
        END { exit !(primary && primary < advance && capture && capture < watcher &&
                     watcher < election && election < first && first < last) }
      ' "$(script_file)"
    }
    When call ordered
    The status should be success
  End

  It "does not grant authority based on a retry window"
    When call grep -E 'RETRY_WINDOW|900|15m' "$(script_file)"
    The status should eq 1
  End

  Describe "wsrep_sst_auth is not persisted (H11)"
    # rsync SST does not use wsrep_sst_auth; writing it to DATA_DIR (a
    # needSnapshot volume) leaked the plaintext root password into snapshots.

    It "does not write wsrep_sst_auth to any file"
      When run sh -c "grep -nE 'wsrep_sst_auth=.*>|> +\"?\\\$?\\{?sst_conf' \"$(script_file)\" || true"
      The status should be success
      The output should equal ""
    End

    It "does not load a defaults-extra-file for SST auth"
      When run sh -c "grep -F 'defaults-extra-file=' \"$(script_file)\" | grep -F 'sst' || true"
      The status should be success
      The output should equal ""
    End

    It "removes any stale .galera-sst-auth.cnf left by a previous chart version"
      When call script_contains "rm -f \"\${DATA_DIR}/.galera-sst-auth.cnf\""
      The status should be success
      The output should include ".galera-sst-auth.cnf"
    End

    It "deletes an existing stale credential and verifies absence"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_DIR}/.galera-sst-auth.cnf"

      When call remove_stale_galera_sst_auth
      The status should be success
      The path "${DATA_DIR}/.galera-sst-auth.cnf" should not be exist
    End

    It "fails startup when deletion of the stale credential fails"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_DIR}/.galera-sst-auth.cnf"
      rm() {
        return 1
      }

      When call remove_stale_galera_sst_auth
      The status should be failure
      The stderr should include "failed to delete stale SST credential"
      The path "${DATA_DIR}/.galera-sst-auth.cnf" should be exist
    End

    It "fails startup when deletion reports success but readback still finds the credential"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_DIR}/.galera-sst-auth.cnf"
      rm() {
        return 0
      }

      When call remove_stale_galera_sst_auth
      The status should be failure
      The stderr should include "still exists after deletion"
      The path "${DATA_DIR}/.galera-sst-auth.cnf" should be exist
    End
  End
End
