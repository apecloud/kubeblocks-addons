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
    mkdir -p "${DATA_DIR}"
  }
  BeforeEach "setup"

  cleanup() {
    rm -rf "${TEST_DIR}"
    unset DATA_DIR POD_NAME MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD PEER_FQDNS
    unset GALERA_PRIMARY_PEER_WAIT_SECONDS GALERA_BOOTSTRAP_DEFER_REASON GALERA_PEER_OBSERVATION
    unset GALERA_PRIOR_GRACEFUL_SHUTDOWN GALERA_STOP_FLAG GALERA_PROC_ROOT SOCK GALERA_SELF_HEAL_TERM_GRACE_SECONDS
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
uuid:    631a68d0-7697-11f1-923e-42be04dfa95f
seqno:   ${1}
safe_to_bootstrap: ${2}
EOF
  }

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
    It "queries peers with TLS disabled and the password only in MYSQL_PWD"
      timeout() {
        echo "$*" >> "${TEST_DIR}/timeout.args"
        case "$*" in
          *" bash -c "*) return 0 ;;
          "5 mariadb "*)
            [ "${MYSQL_PWD:-}" = "$MARIADB_ROOT_PASSWORD" ] || return 1
            printf "wsrep_cluster_status\tPrimary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive quiet
      The status should be success
      The output should include "wsrep_cluster_status=Primary"
      The contents of file "${TEST_DIR}/timeout.args" should include "--ssl=0"
      The contents of file "${TEST_DIR}/timeout.args" should include "-P3306"
      The contents of file "$TEST_DIR/timeout.args" should not include "-p"
      The contents of file "$TEST_DIR/timeout.args" should not include "$MARIADB_ROOT_PASSWORD"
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

    It "probes a duplicated non-Primary peer only once"
      PEER_FQDNS=peer-a,peer-a
      timeout() {
        case "$*" in
          *" bash -c "*) return 0 ;;
          *" mariadb "*"-h peer-a "*)
            echo peer-a >> "$TEST_DIR/probes"
            printf "wsrep_cluster_status\tnon-Primary\n"; return 0 ;;
        esac
        return 1
      }

      When call _any_peer_alive
      The status should be failure
      The output should include "not Primary, skipping"
      The contents of file "$TEST_DIR/probes" should equal "peer-a"
    End

    Context "failed status queries"
      Parameters
        Primary primary
        non-Primary uncertain
      End
      It "classifies $1 from a timed-out status query as $2"
        reported=$1
        timeout() {
          [ "$2" = bash ] && return 0
          printf "wsrep_cluster_status\t%s\n" "$reported"
          return 124
        }
        sleep() { :; }

        When call _any_peer_alive
        The status should be success
        The variable GALERA_PEER_OBSERVATION should equal "$2"
        The output should not equal ""
      End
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

  Describe "should_bootstrap()"
    Context "safe_to_bootstrap=0"
      Parameters:value 7 -1
      It "allows pod-0 to join without bootstrapping with seqno=$1 and safe_to_bootstrap=0"
        POD_NAME="mdb-galera-mariadb-0"
        write_grastate "$1" 0
        _any_peer_alive() { return 1; }

        When call should_bootstrap
        The status should be failure
        The output should equal ""
        The contents of file "${DATA_DIR}/grastate.dat" should include "safe_to_bootstrap: 0"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
      End
    End

    It "allows pod-0 bootstrap when grastate is already safe"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 1
      _any_peer_alive() {
        return 1
      }

      When call should_bootstrap
      The status should be success
      The output should include "grastate.dat: safe_to_bootstrap=1"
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
      The output should include "Peer state is uncertain"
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
      The output should include "safe_to_bootstrap=1 and prior graceful-shutdown marker present"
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

    It "allows non-pod-0 bootstrap when Galera marks it safe after clean shutdown"
      POD_NAME="mdb-galera-mariadb-1"
      write_grastate 9 1
      _any_peer_alive() {
        return 1
      }

      When call should_bootstrap
      The status should be success
      The output should include "grastate.dat: safe_to_bootstrap=1"
    End

    Context "grastate field validation"
      Context "unreachable peers after graceful shutdown"
        Parameters
          7 1:0
          7:0 1
        End
        It "refuses bootstrap with seqno=$1 and safe_to_bootstrap=$2 despite a graceful shutdown"
          POD_NAME="mdb-galera-mariadb-0"
          GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
          write_grastate "$1" "$2"
          timeout() { return 124; }
          mariadbd() { :; }

          When call should_bootstrap
          The status should be failure
          The output should include "Refusing automatic Galera crash recovery bootstrap"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
        End
      End

      Context "missing whitespace after a field colon"
        Parameters
          "seqno:7"  "safe_to_bootstrap: 1"
          "seqno: 7" "safe_to_bootstrap:1"
          "seqno: 7" "safe_to_bootstrap:0"
        End
        It "defers startup with $1 and $2"
          POD_NAME="mdb-galera-mariadb-0"
          GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
          printf '%s\n' "$1" "$2" > "${DATA_DIR}/grastate.dat"
          timeout() { return 124; }
          mariadbd() { :; }

          When call should_bootstrap
          The status should be failure
          The output should include "Refusing automatic Galera crash recovery bootstrap"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
        End
      End

      It "refuses ordinary join with safe_to_bootstrap=0:1"
        write_grastate 7 0:1
        _any_peer_alive() { return 1; }
        mariadbd() { :; }

        When call should_bootstrap
        The status should be failure
        The output should include "Refusing automatic Galera crash recovery bootstrap"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
      End

      It "accepts spaces and tabs around bootstrap values"
        printf 'seqno:\t 7 \t\nsafe_to_bootstrap:\t 1 \t\n' > "${DATA_DIR}/grastate.dat"
        _any_peer_alive() { return 1; }

        When call should_bootstrap
        The status should be success
        The output should include "will bootstrap"
      End

      It "accepts spaces and tabs around ordinary join values"
        printf 'seqno:\t -1 \t\nsafe_to_bootstrap:\t 0 \t\n' > "${DATA_DIR}/grastate.dat"
        _any_peer_alive() { return 1; }

        When call should_bootstrap
        The status should be failure
        The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
      End
    End

    Context "sole Primary crash"
      Parameters:value 0 1
      It "refuses pod-$1 bootstrap after a sole Primary crash (-1/1)"
        POD_NAME="mdb-galera-mariadb-$1"
        write_grastate -1 1
        _any_peer_alive() { return 1; }
        mariadbd() { :; }

        When call should_bootstrap
        The status should be failure
        The output should include "Refusing automatic Galera crash recovery bootstrap"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
      End
    End

    It "refuses -1/1 with a prior shutdown marker and uncertain peers"
      write_grastate -1 1
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
      timeout() { return 124; }
      mariadbd() { :; }

      When call should_bootstrap
      The status should be failure
      The output should include "Refusing automatic Galera crash recovery bootstrap"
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
        echo "$*" > "$TEST_DIR/recover.args"
        printf "WSREP: Recovered position: 631a68d0-7697-11f1-923e-42be04dfa95f:7\n"
      }

      When call should_bootstrap
      The status should be failure
      The output should include "Refusing automatic Galera crash recovery bootstrap"
      The output should include "wsrep-recover: seqno=7"
      The contents of file "$TEST_DIR/recover.args" should include "--user=mysql --datadir=$DATA_DIR --wsrep-cluster-address=gcomm:// --wsrep-recover"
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

  It "starts pod-0 as a joiner when safe_to_bootstrap=0"
    POD_NAME=mdb-galera-mariadb-0
    write_grastate -1 0
    start_joiner() {
      "$BASH" -s -- "$(script_file)" <<'JOINER'
__SOURCED__=1 source "$1"
setup_data_dir() { :; }
_any_peer_alive() { return 1; }
sleep() { if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then exit 0; fi; }
_run_mariadbd() { wait; echo "$*" > "$DATA_DIR/args"; }
main
JOINER
    }
    When run start_joiner
    The status should be success
    The output should include "Joining Galera cluster"
    The contents of file "$DATA_DIR/args" should include "--wsrep-cluster-address=gcomm://mdb-galera-mariadb-0"
    The contents of file "$DATA_DIR/args" should not include "--wsrep-new-cluster"
  End

  It "clears stale probe markers before shutdown evidence capture fails"
    touch "$DATA_DIR/.galera-role" "$DATA_DIR/.galera-synced" "$DATA_DIR/.galera-shutting-down"
    When run "$BASH" -c '
      __SOURCED__=1 source "$1"
      setup_data_dir() { :; }
      mv() { return 1; }
      main
    ' bash "$(script_file)"
    The status should be failure
    The stderr should include "could not promote graceful-shutdown marker"
    The path "$DATA_DIR/.galera-role" should not be exist
    The path "$DATA_DIR/.galera-synced" should not be exist
    The path "$DATA_DIR/.galera-shutting-down" should be exist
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
  if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then exit 0; fi
  wait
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
    The output should include "_interrupt_startup 143"
    The path "$DATA_DIR/started" should not be exist
  End

  Describe "PID 1 supervisor"
    # Run the fixture in a separate bash so $$ and $PPID are the actual child
    # and supervisor, including on macOS where /proc is unavailable.
    setup_child() {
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
        should_bootstrap() { return 0; }
        _watch_galera() { [ ! -e "$DATA_DIR/sst_in_progress" ]; }
        _run_mariadbd() { wait "$GALERA_WATCHER_PID"; }
        ( main ) || return 1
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

    # The watcher may clear stale role/liveness state, but it must preserve the
    # retry-pending bootstrap authority until this process has positively
    # observed itself Synced in a Primary component. Otherwise an entrypoint or
    # MariaDB failure after exec consumes the only retryable proof of the
    # orderly shutdown and recreates the full-stop deadlock.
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

    It "atomically promotes the prior shutdown marker into retry-pending bootstrap authority"
      touch "${DATA_DIR}/.galera-shutting-down"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_DIR}/.galera-shutting-down" should not be exist
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
    End

    It "recaptures retry-pending bootstrap authority after an earlier launch failure"
      touch "${DATA_DIR}/.galera-bootstrap-pending"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
    End

    It "collapses a retried preStop marker while preserving retry-pending authority"
      touch "${DATA_DIR}/.galera-bootstrap-pending"
      touch "${DATA_DIR}/.galera-shutting-down"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
      The path "${DATA_DIR}/.galera-shutting-down" should not be exist
    End

    It "fails closed when a retried preStop marker cannot be collapsed"
      touch "${DATA_DIR}/.galera-bootstrap-pending"
      touch "${DATA_DIR}/.galera-shutting-down"
      rm() { return 1; }

      When call _capture_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "could not collapse duplicate graceful-shutdown marker"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
      The path "${DATA_DIR}/.galera-shutting-down" should be exist
    End

    It "records no prior graceful shutdown when the marker is absent"
      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
    End

    It "preserves retry-pending authority across a failed launch and re-elects on the next container attempt"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 1
      touch "${DATA_DIR}/.galera-shutting-down"
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }
      capture_elect_fail_and_retry() {
        _capture_prior_graceful_shutdown_evidence && should_bootstrap || return 1
        [ -e "${DATA_DIR}/.galera-bootstrap-pending" ] || return 1
        GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
        _capture_prior_graceful_shutdown_evidence && should_bootstrap
      }

      When call capture_elect_fail_and_retry
      The status should be success
      The output should include "safe_to_bootstrap=1 and prior graceful-shutdown marker present"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
    End

    It "completes retry-pending authority after positive Primary convergence"
      touch "${DATA_DIR}/.galera-bootstrap-pending"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1

      When call _complete_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should not be exist
    End

    It "fails closed when retry-pending authority disappears before convergence"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1

      When call _complete_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "disappeared before Primary convergence"
    End

    It "retries later when converged authority cannot yet be removed"
      touch "${DATA_DIR}/.galera-bootstrap-pending"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
      rm() { return 1; }

      When call _complete_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "could not complete"
      The path "${DATA_DIR}/.galera-bootstrap-pending" should be exist
    End

    It "leaves the filesystem untouched when no prior marker was captured"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=0

      When call _complete_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
    End

    It "completes pending authority only on a Synced Primary watcher tick"
      exercise_watcher() {
        export GALERA_SYNCERCTL_BIN="$TEST_DIR/absent"
        touch "$DATA_DIR/.galera-shutting-down"
        _capture_prior_graceful_shutdown_evidence || exit 1
        python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
        tick=0
        chown() { :; }
        timeout() {
          case "$tick" in
            0) printf "wsrep_local_state\t2\nwsrep_cluster_status\tPrimary\n" ;;
            1) printf "wsrep_local_state\t4\nwsrep_cluster_status\tnon-Primary\n" ;;
            2) printf "wsrep_local_state\t4\nwsrep_cluster_status\tPrimary\n" ;;
          esac
        }
        sleep() {
          if [ "$tick" -lt 2 ]; then
            [ -f "$DATA_DIR/.galera-bootstrap-pending" ] || exit 11
            tick=$((tick+1))
          else
            [ ! -e "$DATA_DIR/.galera-bootstrap-pending" ] && [ -f "$DATA_DIR/.galera-synced" ] || exit 12
            exit 0
          fi
        }
        _watch_galera "$SOCK"
      }
      When run exercise_watcher
      The status should be success
    End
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

  Describe "syncerctl recovery"
    setup_election() {
      export TEST_DIR POD_UID=uid-1 GALERA_RUNTIME_STATE_DIR="$TEST_DIR"
      export GALERA_SYNCERCTL_BIN="$TEST_DIR/syncerctl"
      export UUID=631a68d0-7697-11f1-923e-42be04dfa95f
      nil=00000000-0000-0000-0000-000000000000
      reported="$DATA_DIR/.galera-recovery-reported"
      enrolled="$DATA_DIR/.galera-recovery-enrolled"
      pending="$DATA_DIR/.galera-bootstrap-pending"
      grastate="$DATA_DIR/grastate.dat"
      calls="$TEST_DIR/calls"
      export ELECT_RC=10 CLAIM_RC=0 RELEASE_RC=0
      recovered="$UUID:66"
      primary_at=0
      max_polls=0
      : > "$calls"
      cat > "$GALERA_SYNCERCTL_BIN" <<'CLI'
#!/bin/sh
echo "$*" >> "$TEST_DIR/calls"
case "$2" in
  --claim) exit "$CLAIM_RC" ;;
  release) exit "$RELEASE_RC" ;;
esac
[ "$(cat "$DATA_DIR/.galera-recovery-reported")" = "$POD_UID" ] || exit 91
[ ! -e "$DATA_DIR/.galera-bootstrap-pending" ] || exit 92
[ "${GALERA_PRIOR_GRACEFUL_SHUTDOWN:-0}" = 0 ] || exit 93
if [ "$ELECT_RC" = 255 ]; then echo 'unknown command "elect"'; fi
exit "$ELECT_RC"
CLI
      chmod +x "$GALERA_SYNCERCTL_BIN"
      chown() { :; }
      timeout() {
        echo "$*" >> "$TEST_DIR/recover"
        [ -z "$recovered" ] || printf 'WSREP: Recovered position: %s\n' "$recovered" >&2
        return "${recover_rc:-0}"
      }
      _any_peer_alive() {
        echo probe >> "$TEST_DIR/probes"
        GALERA_PEER_OBSERVATION=uncertain
        if [ "$primary_at" -gt 0 ] && [ "$(wc -l < "$TEST_DIR/probes")" -ge "$primary_at" ]; then
          GALERA_PEER_OBSERVATION=primary
        fi
        return 0
      }
      # Bound even a permanently blocked startup. A failed sleep ends the fixture.
      sleep() {
        echo "$1" >> "$TEST_DIR/polls"
        [ "$(wc -l < "$TEST_DIR/polls")" -le "$max_polls" ]
      }
      _watch_galera() { touch "$TEST_DIR/watcher"; }
      _run_mariadbd() {
        wait "$GALERA_WATCHER_PID" || return 1
        printf '%s\n' "$@" > "$TEST_DIR/args"
        echo "$GALERA_PRIOR_GRACEFUL_SHUTDOWN" > "$TEST_DIR/graceful"
      }
      start() { main > "$TEST_DIR/stdout" 2> "$TEST_DIR/stderr"; }
    }
    BeforeEach setup_election

    It "keeps legacy pod-0 bootstrap without a syncerctl binary"
      rm "$GALERA_SYNCERCTL_BIN"
      POD_NAME=mariadb-0
      When call start
      The status should be success
      The contents of file "$TEST_DIR/args" should include "--wsrep-new-cluster"
      The path "$reported" should not be exist
      The path "$enrolled" should not be exist
    End

    It "requires the all-empty election result even on pod-0"
      POD_NAME=mariadb-0
      ELECT_RC=12
      When call start
      The status should be success
      The contents of file "$calls" should equal "elect --empty --override-annotation galera.kubeblocks.io/proceed-without"
      The contents of file "$TEST_DIR/args" should include "--wsrep-new-cluster"
      The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
      The contents of file "$enrolled" should equal "$POD_UID"
      The path "$reported" should not be exist
      The path "$TEST_DIR/recover" should not be exist
    End

    Context "blocked before startup"
      Parameters
        non-executable
        broken-link
        no-uid
        1
        126
        127
        255
        10
      End
      It "polls without starting the watcher or falling back on $1"
        POD_NAME=mariadb-0
        max_polls=1
        touch "$DATA_DIR/.galera-role" "$DATA_DIR/.galera-synced"
        case "$1" in
          non-executable) chmod -x "$GALERA_SYNCERCTL_BIN" ;;
          broken-link) rm "$GALERA_SYNCERCTL_BIN"; ln -s missing "$GALERA_SYNCERCTL_BIN" ;;
          no-uid) unset POD_UID ;;
          *) ELECT_RC="$1" ;;
        esac
        When call start
        The status should be failure
        The contents of file "$TEST_DIR/polls" should equal "$(printf '3\n3')"
        The path "$TEST_DIR/watcher" should not be exist
        The path "$TEST_DIR/args" should not be exist
        The path "$DATA_DIR/.galera-role" should not be exist
        The path "$DATA_DIR/.galera-synced" should not be exist
      End
    End

    It "claims a graceful stop without recovering or consuming the pending marker"
      write_grastate 120 1
      touch "$DATA_DIR/.galera-shutting-down"
      When call start
      The status should be success
      The contents of file "$calls" should equal "elect --claim --group $UUID --position 120"
      The contents of file "$grastate" should include "seqno:   120"
      The contents of file "$enrolled" should equal "$POD_UID"
      The path "$pending" should be file
      The path "$TEST_DIR/recover" should not be exist
      The contents of file "$TEST_DIR/args" should include "--wsrep-new-cluster"
      The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
    End

    It "retries a failed claim without reporting or discarding the credential"
      write_grastate 120 1
      touch "$pending"
      CLAIM_RC=255
      When call start
      The status should be failure
      The contents of file "$calls" should equal "elect --claim --group $UUID --position 120"
      The path "$pending" should be file
      The path "$reported" should not be exist
      The path "$TEST_DIR/args" should not be exist
    End

    Context "withdrawal of stale graceful evidence"
      Parameters
        refused
        negative
        reported
      End
      It "revokes $1 evidence on disk and in the parent before reporting"
        write_grastate 120 1
        touch "$pending"
        CLAIM_RC=10
        case "$1" in
          negative) write_grastate -1 1 ;;
          reported) touch "$reported" ;;
        esac
        timeout() {
          grep -q '^safe_to_bootstrap: 0$' "$grastate" || return 1
          [ ! -e "$pending" ] && [ "$GALERA_PRIOR_GRACEFUL_SHUTDOWN" = 0 ] || return 1
          echo "WSREP: Recovered position: $UUID:91"
        }
        ELECT_RC=0
        expected="elect --group $UUID --position 91 --override-annotation galera.kubeblocks.io/proceed-without"
        if [ "$1" = refused ]; then expected="$(printf 'elect --claim --group %s --position 120\n%s' "$UUID" "$expected")"; fi
        When call start
        The status should be success
        The contents of file "$calls" should equal "$expected"
        The contents of file "$TEST_DIR/graceful" should equal 0
        The path "$pending" should not be exist
      End
    End

    scan_count() { awk 'END {print NR}' "$TEST_DIR/recover"; }

    Context "disk classification"
      Parameters
        missing         grouped  66
        ibdata          grouped  66
        nil-grastate    grouped  66
        nil-recovered   grouped  -1
        negative        grouped  -1
        both-nil        ungrouped  66
        no-checkpoint   ungrouped  -1
        sst             ungrouped  -1
        sst-link        ungrouped  -1
        invalid-file    failed  -
        grastate-link   failed  -
        mismatch        failed  -
        timeout         failed  -
        bad-exit        failed  -
        no-position     failed  -
        invalid-uuid    failed  -
        invalid-seqno   failed  -
        invalid-gtid    failed  -
      End
      It "reports $1 without authorizing bootstrap"
        mkdir "$DATA_DIR/mysql"
        write_grastate -1 0
        scans=1
        case "$1" in
          missing) rm "$grastate" ;;
          ibdata) rm "$grastate"; rmdir "$DATA_DIR/mysql"; touch "$DATA_DIR/ibdata1" ;;
          nil-grastate) echo "uuid: $nil" > "$grastate" ;;
          nil-recovered) recovered="$nil:66" ;;
          negative) recovered="$UUID:-2" ;;
          both-nil) echo "uuid: $nil" > "$grastate"; recovered="$nil:66" ;;
          no-checkpoint) rm "$grastate"; recovered="$UUID:-1" ;;
          sst) touch "$DATA_DIR/sst_in_progress"; scans=0 ;;
          sst-link) ln -s absent "$DATA_DIR/sst_in_progress"; scans=0 ;;
          invalid-file) echo "uuid: invalid" > "$grastate"; scans=0 ;;
          grastate-link) rm "$grastate"; ln -s absent "$grastate"; scans=0 ;;
          mismatch) recovered="731a68d0-7697-11f1-923e-42be04dfa95f:66" ;;
          timeout) recover_rc=124 ;;
          bad-exit) recover_rc=1 ;;
          no-position) recovered="" ;;
          invalid-uuid) recovered="abc:66" ;;
          invalid-seqno) recovered="$UUID:66x" ;;
          invalid-gtid) recovered="$UUID:66,1-2" ;;
        esac
        case "$2" in
          grouped) expected="--eligible=false --group $UUID --position $3" ;;
          ungrouped) expected="--eligible=false --position $3" ;;
          failed) expected="--probe-failed" ;;
        esac
        : > "$TEST_DIR/recover"
        When call start
        The status should be failure
        The contents of file "$calls" should equal "elect $expected --override-annotation galera.kubeblocks.io/proceed-without"
        The result of function scan_count should equal "$scans"
        The contents of file "$reported" should equal "$POD_UID"
        The path "$TEST_DIR/args" should not be exist
      End
    End

    It "kills a recovery that ignores TERM and reports probe failure within the retry budget"
      write_grastate -1 0
      unset -f timeout
      export PATH="$TEST_DIR:$PATH"
      GALERA_WSREP_RECOVER_TIMEOUT_SECONDS=0.5
      GALERA_WSREP_RECOVER_KILL_AFTER_SECONDS=0.2
      cat > "$TEST_DIR/mariadbd" <<'DB'
#!/bin/sh
trap '' TERM
: > "$TEST_DIR/recover.started"
exec /bin/sleep 8
DB
      chmod +x "$TEST_DIR/mariadbd"
      started=$SECONDS
      When call start
      The status should be failure
      The path "$TEST_DIR/recover.started" should be file
      Assert [ "$((SECONDS - started))" -lt 5 ]
      The contents of file "$calls" should equal "elect --probe-failed --override-annotation galera.kubeblocks.io/proceed-without"
      The path "$TEST_DIR/watcher" should not be exist
    End

    It "retries failed probes while caching a successful recovery across elections"
      write_grastate -1 0
      timeout() {
        echo "$*" >> "$TEST_DIR/recover"
        if [ "$(wc -l < "$TEST_DIR/recover")" -eq 1 ]; then return 124; fi
        echo "WSREP: Recovered position: $UUID:66"
      }
      max_polls=2
      When call start
      The status should be failure
      The result of function scan_count should equal 2
      The contents of file "$calls" should include "--probe-failed"
      The contents of file "$calls" should include "--group $UUID --position 66"
    End

    Context "candidate election"
      Parameters
        0
        11
      End
      It "uses the last recovered position and maps exit $1 to the correct group"
        write_grastate 12 0
        ELECT_RC="$1"
        recovered="$(printf '%s:10\n[Note] WSREP: Recovered position: %s:66,1-2-3' "$UUID" "$UUID")"
        address=$(build_cluster_address)
        When call start
        The status should be success
        The contents of file "$TEST_DIR/recover" should equal "--kill-after=10 600 mariadbd --user=mysql --datadir=$DATA_DIR --wsrep-cluster-address=$address --skip-networking --disable-log-error --wsrep-recover"
        The contents of file "$calls" should equal "elect --group $UUID --position 66 --override-annotation galera.kubeblocks.io/proceed-without"
        The contents of file "$grastate" should include "seqno: -1"
        The contents of file "$grastate" should include "safe_to_bootstrap: 1"
        The contents of file "$TEST_DIR/args" should include "--wsrep-new-cluster"
        if [ "$1" = 0 ]; then
          The contents of file "$TEST_DIR/args" should include "--wsrep-start-position=$UUID:66,1-2-3"
        else
          The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
        fi
        The contents of file "$enrolled" should equal "$POD_UID"
        The path "$reported" should not be exist
      End
    End

    It "keeps an interrupted SST ineligible until join and clears its marker before the watcher"
      touch "$DATA_DIR/sst_in_progress"
      expected="elect --eligible=false --position -1 --override-annotation galera.kubeblocks.io/proceed-without"
      primary_at=2
      sleep() { [ -f "$DATA_DIR/sst_in_progress" ] && [ "$(cat "$calls")" = "$expected" ]; }
      _watch_galera() { [ ! -e "$DATA_DIR/sst_in_progress" ]; }

      When call start
      The status should be success
      The contents of file "$calls" should equal "$(printf '%s\nelect release' "$expected")"
      The path "$TEST_DIR/recover" should not be exist
      The path "$DATA_DIR/sst_in_progress" should not be exist
      The path "$reported" should not be exist
      The contents of file "$enrolled" should equal "$POD_UID"
      The contents of file "$TEST_DIR/args" should not include "--wsrep-new-cluster"
      The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
    End

    Context "a peer becomes Primary"
      Parameters
        10
        0
        11
      End
      It "withdraws after exit $1 and joins from the recovered position"
        write_grastate 12 0
        ELECT_RC="$1"
        primary_at=2
        max_polls=1
        When call start
        The status should be success
        The contents of file "$calls" should include "elect release"
        The contents of file "$grastate" should include "seqno: -1"
        The contents of file "$grastate" should include "safe_to_bootstrap: 0"
        The contents of file "$TEST_DIR/args" should include "--wsrep-start-position=$UUID:66"
        The contents of file "$TEST_DIR/args" should not include "--wsrep-new-cluster"
        The path "$reported" should not be exist
      End
    End

    Context "pre-bootstrap recheck"
      Parameters
        claim
        empty
      End
      It "joins instead when a Primary appears after $1 authorization"
        primary_at=2
        if [ "$1" = claim ]; then
          write_grastate 7 1
          touch "$pending"
        else
          ELECT_RC=12
        fi
        When call start
        The status should be success
        The contents of file "$calls" should include "elect release"
        The contents of file "$TEST_DIR/args" should not include "--wsrep-new-cluster"
        The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
        The path "$pending" should not be exist
        The path "$reported" should not be exist
        The contents of file "$enrolled" should equal "$POD_UID"
      End
    End

    It "retries marker cleanup before probing any peer"
      mkdir "$DATA_DIR/.galera-role"
      max_polls=1
      When call start
      The status should be failure
      The contents of file "$TEST_DIR/polls" should equal "$(printf '3\n3')"
      The path "$TEST_DIR/probes" should not be exist
      The path "$TEST_DIR/watcher" should not be exist
    End

    Context "direct join"
      Parameters
        new
        replaced
        enrolled
        reported
      End
      It "honors the Pod UID and report on $1 startup"
        primary_at=1
        write_grastate 7 1
        touch "$pending"
        expected="elect release"
        case "$1" in
          replaced) echo old-uid > "$enrolled" ;;
          enrolled) echo "$POD_UID" > "$enrolled"; expected="" ;;
          reported) echo "$POD_UID" > "$enrolled"; touch "$reported" ;;
        esac
        When call start
        The status should be success
        The contents of file "$calls" should equal "$expected"
        The contents of file "$enrolled" should equal "$POD_UID"
        The path "$reported" should not be exist
        The path "$pending" should not be exist
        The contents of file "$TEST_DIR/graceful" should equal 0
        The contents of file "$grastate" should include "safe_to_bootstrap: 0"
        The contents of file "$TEST_DIR/args" should not include "--wsrep-new-cluster"
        The contents of file "$TEST_DIR/args" should not include "--wsrep-start-position"
        The path "$TEST_DIR/recover" should not be exist
      End
    End

    Context "persistence and withdrawal errors"
      Parameters
        report
        enroll
        delete
        release
        rewrite
      End
      It "blocks startup on $1 failure"
        ELECT_RC=12
        case "$1" in
          report) mkdir "$reported" ;;
          enroll) mkdir "$enrolled" ;;
          delete) rm() { if [[ "$*" == *".galera-recovery-reported"* ]]; then return 1; fi; command rm "$@"; } ;;
          release) primary_at=1; RELEASE_RC=1; touch "$reported" ;;
          rewrite) write_grastate 5 0; ELECT_RC=0
            mv() { if [[ "$*" == *"grastate.dat"* ]]; then return 1; fi; command mv "$@"; } ;;
        esac
        When call start
        The status should be failure
        The path "$TEST_DIR/args" should not be exist
        The path "$TEST_DIR/watcher" should not be exist
        if [ "$1" = report ]; then
          The contents of file "$calls" should equal ""
        fi
      End
    End

    It "adds missing grastate fields without discarding other keys"
      printf 'version: 2.1\nuuid: %s\n' "$UUID" > "$grastate"
      When call _rewrite_grastate_fields -1 1
      The status should be success
      The contents of file "$grastate" should equal "$(printf 'version: 2.1\nuuid: %s\nseqno: -1\nsafe_to_bootstrap: 1' "$UUID")"
    End

    Context "startup signals"
      Parameters
        recover TERM 143
        elect TERM 143
        elect INT 130
        poll TERM 143
      End
      It "interrupts $1 promptly on $2 and cleans up the child"
        interrupt_startup() {
          PEER_FQDNS="$POD_NAME" python3 - "$BASH" "$(script_file)" "$@" <<'PY'
import os, pathlib, signal, subprocess, sys, time
shell, script, phase, sig, status = sys.argv[1:]
root = pathlib.Path(os.environ["TEST_DIR"])
data = root / "data"
if phase == "recover":
    (data / "mysql").mkdir()
for name in ["timeout", "syncerctl", "sleep", "chown"]:
    stub = root / name
    command = "exit 0" if name == "chown" else "exit 10"
    if name == dict(recover="timeout", elect="syncerctl", poll="sleep")[phase]:
        command = 'echo $$ > "$TEST_DIR/child.pid"\nexec /bin/sleep 20'
    if name == "sleep":
        command = 'if [ "$1" != 3 ]; then exec /bin/sleep "$@"; fi\n' + command
    stub.write_text("#!/bin/sh\n" + command + "\n")
    stub.chmod(0o755)
os.environ["PATH"] = str(root) + ":" + os.environ["PATH"]
# Parallel ShellSpec workers can inherit SIG_IGN for INT from a background
# shell. Give the entrypoint the foreground signal disposition used in a Pod.
signal.signal(signal.SIGINT, signal.SIG_DFL)
p = subprocess.Popen([shell, script], start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    for _ in range(1000):
        child = root / "child.pid"
        if child.exists() and child.stat().st_size:
            break
        time.sleep(0.01)
    pid = int(child.read_text())
    p.send_signal(getattr(signal, "SIG" + sig))
    rc = p.wait(timeout=3)
    assert rc == int(status), rc
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError("startup child left running")
    assert not list(root.glob(".galera-recover*"))
finally:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
PY
        }
        When call interrupt_startup "$1" "$2" "$3"
        The status should be success
        The error should equal ""
      End
    End
  End

  Describe "watcher health release"
    setup_health() {
      export TEST_DIR POD_UID=uid-1 GALERA_RUNTIME_STATE_DIR="$TEST_DIR"
      export GALERA_SYNCERCTL_BIN="$TEST_DIR/syncerctl"
      export POST_UUID=631a68d0-7697-11f1-923e-42be04dfa95f POST_ADDRS=10.0.0.1:3306
      export POST_STATE=4 POST_STATUS=Primary
      STATE=4 CLUSTER_STATUS=Primary WSREP_UUID="$POST_UUID" WSREP_INCOMING="$POST_ADDRS"
      ELECT_RELEASE_FILE="$TEST_DIR/.galera-elect-release-$POD_UID"
      ELECT_RELEASE_BG_PID="" ELECT_RELEASE_LAST_FAIL_TS=0
      cat > "$GALERA_SYNCERCTL_BIN" <<'CLI'
#!/bin/sh
echo "$*" >> "$TEST_DIR/order"
if [ "$3" = --print-token ]; then
  if [ -f "$TEST_DIR/slow" ]; then
    for i in 1 2 3 4 5 6 7 8 9 10; do
      [ -f "$TEST_DIR/slow" ] || break
      sleep 0.1
    done
    [ ! -f "$TEST_DIR/slow" ] || touch "$TEST_DIR/blocked"
  fi
  echo "${TOKEN-test_tok-1}"
  exit "${TOKEN_RC:-0}"
fi
exit "${RELEASE_RC:-0}"
CLI
      chmod +x "$GALERA_SYNCERCTL_BIN"
      chown() { :; }
      timeout() {
        [ "$1 $2" = '5 mariadb' ] && [ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] || return 1
        [[ "$*" == *"-S $SOCK "* && "$*" != *"-p"* ]] || return 1
        echo sql >> "$TEST_DIR/order"
        printf 'wsrep_cluster_state_uuid\t%s\nwsrep_incoming_addresses\t%s\n' "$POST_UUID" "$POST_ADDRS"
        printf 'wsrep_cluster_status\t%s\nwsrep_local_state\t%s\n' "$POST_STATUS" "$POST_STATE"
      }
    }
    BeforeEach setup_health

    It "checks health after fetching the token and publishes only the new snapshot"
      WSREP_UUID=stale WSREP_INCOMING=stale
      When call _release_healthy
      The status should be success
      The contents of file "$TEST_DIR/order" should equal "$(printf 'elect release --print-token\nsql\nelect release --token test_tok-1 --group %s --member-ips %s' "$POST_UUID" "$POST_ADDRS")"
      The contents of file "$ELECT_RELEASE_FILE" should include "|$POST_UUID|$POST_ADDRS"
    End

    Context "incomplete health snapshot"
      Parameters
        token-error
        token-noise
        joining
        non-primary
        zero-uuid
        no-address
        stale-token
      End
      It "does not cache success for $1"
        case "$1" in
          token-error) export TOKEN_RC=255 ;;
          token-noise) export TOKEN="unknown command" ;;
          joining) POST_STATE=2 ;;
          non-primary) POST_STATUS=non-Primary ;;
          zero-uuid) POST_UUID=00000000-0000-0000-0000-000000000000 ;;
          no-address) POST_ADDRS="" ;;
          stale-token) export RELEASE_RC=1 ;;
        esac
        When call _release_healthy
        The status should be failure
        The path "$ELECT_RELEASE_FILE" should not be exist
        if [ "$1" != stale-token ]; then
          The contents of file "$TEST_DIR/order" should not include "--token "
        fi
      End
    End

    It "keeps writing both markers while a single release is in flight"
      heartbeat() {
        touch "$TEST_DIR/slow"
        python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
        tick=0
        sleep() {
          [ "$(cat "$DATA_DIR/.galera-role")" = primary ] && [ -e "$DATA_DIR/.galera-synced" ] || exit 1
          if [ "$tick" = 0 ]; then
            rm "$DATA_DIR/.galera-role" "$DATA_DIR/.galera-synced"
            tick=1
            for ((i=0; i<100; i++)); do
              grep -q -- '--print-token' "$TEST_DIR/order" && return 0
              command sleep 0.01
            done
            exit 2
          fi
          rm "$TEST_DIR/slow"
          wait "$ELECT_RELEASE_BG_PID" || exit 3
          [ "$(grep -c -- '--print-token' "$TEST_DIR/order")" -eq 1 ] || exit 4
          exit 0
        }
        _watch_galera "$SOCK"
      }
      When run heartbeat
      The status should be success
      The path "$TEST_DIR/blocked" should not be exist
      The path "$ELECT_RELEASE_FILE" should be file
    End

    It "reaps failed children, backs off, and refreshes changed or expired membership"
      ticks() {
        fake_time=100
        date() { echo "$fake_time"; }
        finish_task() {
          [ -n "$ELECT_RELEASE_BG_PID" ] || return 1
          for ((i=0; i<200; i++)); do
            kill -0 "$ELECT_RELEASE_BG_PID" 2>/dev/null || break
            command sleep 0.01
          done
          _elect_release_tick
          [ -z "$ELECT_RELEASE_BG_PID" ]
        }
        export RELEASE_RC=1
        _elect_release_tick
        finish_task && [ "$ELECT_RELEASE_LAST_FAIL_TS" = 100 ] || return 1
        fake_time=105
        _elect_release_tick
        [ -z "$ELECT_RELEASE_BG_PID" ] || return 1
        RELEASE_RC=0 fake_time=106
        _elect_release_tick
        finish_task || return 1
        fake_time=165
        _elect_release_tick
        [ -z "$ELECT_RELEASE_BG_PID" ] || return 1
        fake_time=166
        _elect_release_tick
        finish_task || return 1
        POST_ADDRS=10.0.0.2:3306 WSREP_INCOMING=10.0.0.2:3306
        _elect_release_tick
        finish_task || return 1
        grep -c -- '--print-token' "$TEST_DIR/order"
      }
      When call ticks
      The status should be success
      The output should equal 4
      The error should include "health release"
    End
  End

  Describe "Galera ComponentDefinition"
    Context "rendered chart"
      Parameters
        default
        override
      End
      It "limits election permissions and resolves the $1 image from ComponentVersion"
        render_galera() {
          local image=docker.io/apecloud/syncer:0.8.2
          local args=()
          if [ "$1" = override ]; then
            image=registry.example.org/test/syncer:elect
            args=(--set image.syncer.registry=registry.example.org,image.syncer.repository=test/syncer,image.syncer.tag=elect)
          fi
          helm template test "$SHELLSPEC_CWD/addons/mariadb" -s templates/cmpd-galera.yaml -s templates/cmpv.yaml "${args[@]}" > "$TEST_DIR/chart" || return 1
          python3 - "$TEST_DIR/chart" "$image" <<'PY'
import sys, yaml
with open(sys.argv[1]) as stream:
    specs = {doc["kind"]: doc["spec"] for doc in yaml.safe_load_all(stream)}
cmpd = specs["ComponentDefinition"]
assert cmpd["policyRules"] == [
    dict(apiGroups=[""], resources=["configmaps"], verbs=["get", "create", "update"]),
    dict(apiGroups=[""], resources=["pods"], verbs=["get", "list"]),
    dict(apiGroups=["apps.kubeblocks.io"], resources=["clusters"], verbs=["get"]),
    dict(apiGroups=[""], resources=["events"], verbs=["create"]),
]
pod = cmpd["runtime"]
init, = pod["initContainers"]
assert init["name"] == "init-syncer" and "image" not in init
assert init["imagePullPolicy"] == "IfNotPresent"
assert init["securityContext"] == dict(runAsUser=0, runAsGroup=0)
assert init["command"] == ["/bin/sh", "-c", "cp -f /bin/syncerctl /tools/syncerctl && chmod 0755 /tools/syncerctl"]
mount = dict(name="tools", mountPath="/tools")
assert init["volumeMounts"] == [mount] and dict(name="tools", emptyDir={}) in pod["volumes"]
db = pod["containers"][0]
assert db["name"] == "mariadb" and mount in db["volumeMounts"]
assert "readinessProbe" in db
assert dict(name="POD_UID", valueFrom=dict(fieldRef=dict(apiVersion="v1", fieldPath="metadata.uid"))) in db["env"]
cv = specs["ComponentVersion"]
images = {r["name"]: r["images"]["init-syncer"] for r in cv["releases"]}
versions = next(rule["releases"] for rule in cv["compatibilityRules"] if "^mariadb-galera-" in rule["compDefs"])
assert versions and all(images[v] == sys.argv[2] for v in versions)
PY
        }
        When call render_galera "$1"
        The status should be success
        The error should equal ""
      End
    End
  End
End
