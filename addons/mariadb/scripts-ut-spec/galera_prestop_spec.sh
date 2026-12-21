# shellcheck shell=bash

Describe "galera-prestop.sh"
  Include ../scripts/galera-prestop.sh

  setup() {
    TEST_DIR=$(mktemp -d)
    DATA_DIR=$TEST_DIR
    MARIADB_ROOT_USER=root
    MARIADB_ROOT_PASSWORD='test password'
    export GALERA_PRESTOP_LOG_PATH="$TEST_DIR/log"
    unset GALERA_PRESTOP_FIRST_SHRINK_SECONDS GALERA_PRESTOP_MAX_WAIT_SECONDS
    unset GALERA_PRESTOP_READ_FAILURE_LIMIT GALERA_PRESTOP_POLL_SECONDS GALERA_PRESTOP_SOCKET
    echo 100000 > "$TEST_DIR/clock"
    echo 0 > "$TEST_DIR/reads"
    views=(1)
    probe_ms=()
  }
  cleanup() { rm -rf "${TEST_DIR:?}"; }
  BeforeEach "setup"
  AfterEach "cleanup"

  # A probe runs in a command substitution. Share its time and read count with main.
  _now_ms() { echo "$(<"$TEST_DIR/clock")"; }
  _now_seconds() { echo "$(( $(_now_ms) / 1000 ))"; }
  advance_ms() { echo "$(( $(_now_ms) + $1 ))" > "$TEST_DIR/clock"; }
  sleep() {
    local fraction=000
    if [[ $1 == *.* ]]; then fraction="${1#*.}000"; fi
    echo "${1%.000}" >> "$TEST_DIR/sleeps"
    advance_ms "$(( ${1%%.*} * 1000 + 10#${fraction:0:3} ))"
  }
  timeout() {
    local probe_seconds=$1
    echo "$(( $(_now_seconds) - 100 )):$1" >> "$TEST_DIR/probes"
    shift
    "$@"
  }
  mariadb() {
    local n sample members position component sync
    n=$(<"$TEST_DIR/reads")
    echo "$((n + 1))" > "$TEST_DIR/reads"
    if [[ -f "$DATA_DIR/.galera-shutting-down" ]]; then
      echo present >> "$TEST_DIR/marker"
    else
      echo missing >> "$TEST_DIR/marker"
    fi
    [[ $1 == "-u$MARIADB_ROOT_USER" && $2 == "-p$MARIADB_ROOT_PASSWORD" &&
       $3 == -S && $4 == "${GALERA_PRESTOP_SOCKET:-/run/mysqld/mysqld.sock}" &&
       $5 == -N && $6 == -s && $7 == -e &&
       $8 == "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_status','wsrep_cluster_size','wsrep_local_index','wsrep_local_state')" ]] || return 1
    # Each sample is "size [index [status [state]]]". Repeat the last view.
    sample=${views[n]:-${views[-1]}}
    case "$sample" in
      error) return 1 ;;
      slow) advance_ms "$((probe_seconds * 1000))"; return 124 ;;
      missing) printf 'wsrep_cluster_size\t1\n'; return 0 ;;
    esac
    if [[ -n ${probe_ms[n]:-} ]]; then advance_ms "${probe_ms[n]}"; fi
    read -r members position component sync <<< "$sample"
    printf 'wsrep_local_state\t%s\nwsrep_cluster_size\t%s\n' "${sync:-4}" "$members"
    printf 'wsrep_local_index\t%s\nwsrep_cluster_status\t%s\n' "${position:-0}" "${component:-Primary}"
  }
  mysqladmin() {
    [[ $1 == "-u$MARIADB_ROOT_USER" && $2 == "-p$MARIADB_ROOT_PASSWORD" &&
       $3 == -h127.0.0.1 && $4 == shutdown ]] || return 1
    local elapsed_ms
    elapsed_ms=$(( $(_now_ms) - 100000 ))
    echo "$elapsed_ms" > "$TEST_DIR/shutdown_ms"
    echo "shutdown $((elapsed_ms / 1000))"
    return 1  # Even a failed shutdown must leave the hook successful.
  }

  It "shuts down a non-waiter after one read without sleeping"
    views=("3 1")
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/reads" should equal 1
    The path "$TEST_DIR/sleeps" should not be exist
    The contents of file "$TEST_DIR/log" should equal "galera-prestop outcome=not-waiter waited=0 size=3 index=1 status=Primary state=4"
  End

  Context "when peers leave in sequence"
    Parameters
      Synced 3 2 1
      Donor "3 0 Primary 2" "2 1 Primary 1" 1
    End
    It "lets the $1 waiter observe 3 -> 2 -> 1 without re-electing on later reads"
      views=("${@:2}")
      When call main
      The status should be success
      The output should equal "shutdown 2"
      The contents of file "$TEST_DIR/log" should include "outcome=last-member waited=2 size=1"
    End
  End

  It "stops immediately outside Primary"
    views=("3 1 non-Primary")
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=not-primary"
  End

  It "stops when the waiter loses Primary even if only one member remains"
    views=(3 "1 0 non-Primary")
    When call main
    The status should be success
    The output should equal "shutdown 1"
    The contents of file "$TEST_DIR/log" should include "outcome=not-primary"
  End

  It "does not let a joiner wait"
    views=("3 0 Primary 1")
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=not-synced"
  End

  Context "when probes fail"
    Parameters
      last-member 5 error missing 3 bad error 1
      unreadable 2 error missing bad
      unreadable 3 3 missing "3 x" "3 0 Primary x"
    End
    It "counts only consecutive failed or malformed reads ($1 at $2 seconds)"
      views=("${@:3}")
      When call main
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  It "bounds a single deletion and shortens the last probes"
    views=(3)
    When call main
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving waited=15"
    The contents of file "$TEST_DIR/probes" should include "13:2"
    The contents of file "$TEST_DIR/probes" should include "14:1"
    The contents of file "$TEST_DIR/reads" should equal 15
  End

  It "allows 45 seconds from entry if only one peer leaves"
    views=(3 2)
    When call main
    The status should be success
    The output should equal "shutdown 45"
    The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=45 size=2"
    The contents of file "$TEST_DIR/probes" should include "44:1"
  End

  Context "when the second successful probe finishes at or after the first deadline"
    Parameters
      2 no-peer-leaving 1000
      2 no-peer-leaving 1001
      1 last-member 1000
      1 last-member 1001
    End
    It "reports $2 immediately for size $1 returned after $3 ms"
      export GALERA_PRESTOP_POLL_SECONDS=14
      views=(3 "$1")
      probe_ms[1]=$3
      When call main
      The status should be success
      The output should equal "shutdown 15"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$((14000 + $3))"
      The contents of file "$TEST_DIR/reads" should equal 2
      The contents of file "$TEST_DIR/log" should include "outcome=$2 waited=15 size=$1"
    End
  End

  It "extends the wait for a shrink completed one millisecond before the first deadline"
    export GALERA_PRESTOP_POLL_SECONDS=14
    views=(3 2 1)
    probe_ms[1]=999
    When call main
    The status should be success
    The output should equal "shutdown 28"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 28999
    The contents of file "$TEST_DIR/log" should include "outcome=last-member"
  End

  Context "when peers have already left"
    Parameters
      1000
      1001
    End
    It "does not wait again when the probe started at 44 seconds takes $1 ms"
      export GALERA_PRESTOP_POLL_SECONDS=11
      views=(3 2)
      probe_ms[4]=$1
      When call main
      The status should be success
      The output should equal "shutdown 45"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$((44000 + $1))"
      The contents of file "$TEST_DIR/probes" should include "44:1"
      The contents of file "$TEST_DIR/reads" should equal 5
      The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=45 size=2"
    End
  End

  It "does not probe with only 999 milliseconds remaining"
    export GALERA_PRESTOP_POLL_SECONDS=14
    views=(3 2)
    probe_ms[0]=1
    When call main
    The status should be success
    The output should equal "shutdown 14"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 14001
    The contents of file "$TEST_DIR/reads" should equal 1
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving"
  End

  It "skips the last sleep when a successful probe leaves less than a second"
    export GALERA_PRESTOP_POLL_SECONDS=13
    views=(3)
    probe_ms[1]=1001
    When call main
    The status should be success
    The output should equal "shutdown 14"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 14001
    The contents of file "$TEST_DIR/sleeps" should equal 13
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving"
  End

  It "rounds probe timeouts down and truncates sleep to the remaining milliseconds"
    export GALERA_PRESTOP_POLL_SECONDS=13
    views=(3)
    probe_ms[0]=250
    When call main
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 15000
    The contents of file "$TEST_DIR/probes" should include "13:1"
    The contents of file "$TEST_DIR/sleeps" should include "1.750"
  End

  Context "with two live members"
    Parameters
      last-member 8 2 2 2 2 2 2 2 2 1
      no-peer-leaving 15 2
    End
    It "uses a first view of two as the baseline ($1)"
      views=("${@:3}")
      When call main
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  It "stops the second survivor immediately"
    views=("2 1")
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=not-waiter"
  End

  Context "when creating the shutdown marker"
    Parameters
      present
      missing
    End
    It "attempts the marker before SQL and handles a singleton immediately (marker $1)"
      if [[ $1 == missing ]]; then DATA_DIR="$TEST_DIR/absent"; fi
      When call main
      The status should be success
      The output should equal "shutdown 0"
      The contents of file "$TEST_DIR/marker" should equal "$1"
      The contents of file "$TEST_DIR/log" should include "outcome=last-member"
      The path "$TEST_DIR/sleeps" should not be exist
    End
  End

  It "keeps replication settings intact and credentials out of the log"
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The contents of file ../scripts/galera-prestop.sh should not include "wsrep_on"
    The contents of file ../scripts/galera-prestop.sh should not include "wsrep_desync"
    The contents of file "$TEST_DIR/log" should not include "$MARIADB_ROOT_PASSWORD"
  End

  It "falls back to a single stderr line if the log sink cannot be opened"
    export GALERA_PRESTOP_LOG_PATH=$TEST_DIR
    When call main
    The status should be success
    The output should equal "shutdown 0"
    The error should equal "galera-prestop outcome=last-member waited=0 size=1 index=0 status=Primary state=4"
  End

  Context "with invalid overrides"
    Parameters
      no-peer-leaving 15 3
      timeout 45 3 2
      unreadable 2 error
    End
    It "falls back to default limits on invalid overrides ($1)"
      export GALERA_PRESTOP_FIRST_SHRINK_SECONDS=-1
      export GALERA_PRESTOP_MAX_WAIT_SECONDS=oops
      export GALERA_PRESTOP_READ_FAILURE_LIMIT=0
      export GALERA_PRESTOP_POLL_SECONDS=1.5
      views=("${@:3}")
      When call main
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  It "charges two 3-second timeouts before the first successful read to the 15-second budget"
    views=(slow slow 3)
    When call main
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/probes" should include "0:3"
    The contents of file "$TEST_DIR/probes" should include "4:3"
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving waited=15"
  End

  It "caps sleep by the shorter total budget and honors a socket override"
    export GALERA_PRESTOP_MAX_WAIT_SECONDS=2
    export GALERA_PRESTOP_POLL_SECONDS=5
    export GALERA_PRESTOP_SOCKET="$TEST_DIR/test.sock"
    views=(3)
    When call main
    The status should be success
    The output should equal "shutdown 2"
    The contents of file "$TEST_DIR/sleeps" should equal 2
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving"
  End
End

Describe "Galera preStop templates"
  It "runs the mounted script under bash and retains parallel pod management"
    When run cat ../templates/cmpd-galera.yaml
    The status should be success
    The output should include 'command: ["/bin/bash", "/scripts/galera-prestop.sh"]'
    The output should not include "wsrep_on"
    The output should include "podManagementPolicy: Parallel"
    The output should include "terminationGracePeriodSeconds: 120"
  End

  It "packages the preStop script in the Galera ConfigMap"
    When run cat ../templates/configmap-scripts-galera.yaml
    The status should be success
    The output should include 'galera-prestop.sh: |-'
    The output should include '{{- .Files.Get "scripts/galera-prestop.sh" | nindent 4 }}'
  End
End
