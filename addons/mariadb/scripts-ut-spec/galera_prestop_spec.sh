# shellcheck shell=bash

Describe "galera-prestop.sh"
  Include ../scripts/galera-prestop.sh

  setup() {
    TEST_DIR=$(mktemp -d)
    DATA_DIR=$TEST_DIR
    MARIADB_ROOT_USER=root
    MARIADB_ROOT_PASSWORD='test password'
    export GALERA_PRESTOP_LOG_PATH="$TEST_DIR/log"
    unset MYSQL_PWD
    unset GALERA_PRESTOP_FIRST_SHRINK_SECONDS GALERA_PRESTOP_MAX_WAIT_SECONDS
    unset GALERA_PRESTOP_READ_FAILURE_LIMIT GALERA_PRESTOP_POLL_SECONDS GALERA_PRESTOP_SOCKET
    echo 100000 > "$TEST_DIR/clock"
    echo 0 > "$TEST_DIR/reads"
    views=(1)
    probe_ms=()
    wake_delay_ms=0
  }
  cleanup() {
    if [[ -d "$TEST_DIR/readonly" ]]; then chmod u+w "$TEST_DIR/readonly"; fi
    rm -rf "${TEST_DIR:?}"
  }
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
    advance_ms "$(( ${1%%.*} * 1000 + 10#${fraction:0:3} + wake_delay_ms ))"
  }
  timeout() {
    local probe_seconds=$1 arg
    echo "$(( $(_now_seconds) - 100 )):$1" >> "$TEST_DIR/probes"
    shift
    for arg in "$@"; do
      [[ $arg != -p* && $arg != --password* ]] || return 1
      [[ -z $MARIADB_ROOT_PASSWORD || $arg != *"$MARIADB_ROOT_PASSWORD"* ]] || return 1
    done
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
    [[ ${MYSQL_PWD+set} == set && ${MYSQL_PWD:-} == "$MARIADB_ROOT_PASSWORD" &&
       $# -eq 7 && $1 == "-u$MARIADB_ROOT_USER" &&
       $2 == -S && $3 == "${GALERA_PRESTOP_SOCKET:-/run/mysqld/mysqld.sock}" &&
       $4 == -N && $5 == -s && $6 == -e &&
       $7 == "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_status','wsrep_cluster_size','wsrep_local_index','wsrep_local_state')" ]] || return 1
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
  time_hook() {
    local rc=0 elapsed_ms
    main || rc=$?
    elapsed_ms=$(( $(_now_ms) - 100000 ))
    echo "$elapsed_ms" > "$TEST_DIR/shutdown_ms"
    echo "shutdown $((elapsed_ms / 1000))"
    return "$rc"
  }

  strip_comments() {
    sed -E '/^[[:space:]]*#/d; s/[[:space:]]+#.*$//' "$1"
  }

  find_admin_calls() {
    local code
    code=$(strip_comments "$1") || return 2
    grep -E '(^|[^[:alnum:]_-])(mysqladmin|mariadb-admin)([^[:alnum:]_-]|$)' <<< "$code"
  }

  It "does not invoke mysqladmin or mariadb-admin"
    When call find_admin_calls ../scripts/galera-prestop.sh
    The status should equal 1
    The output should be blank
    The error should be blank
  End

  It "shuts down the tail after one read without sleeping"
    views=("3 2")
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/reads" should equal 1
    The path "$TEST_DIR/sleeps" should not be exist
    The contents of file "$TEST_DIR/log" should match pattern "galera-prestop at=????-??-??T??:??:??Z outcome=tail waited=0 size=3 index=2 status=Primary state=4"
  End

  Context "when a member starts in the middle of the view"
    Parameters
      1 3 "3 1" "3 1" "3 1" "2 1"
      2 2 "5 2" "4 2" "3 2"
    End
    It "keeps index $1 running until it observes the new tail at $2 seconds"
      views=("${@:3}")
      When call time_hook
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/reads" should equal "$(($2 + 1))"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$(($2 * 1000))"
      The contents of file "$TEST_DIR/log" should include "outcome=tail waited=$2 size=$(($1 + 1)) index=$1"
    End
  End

  Context "when peers leave in sequence"
    Parameters
      Synced 3 2 1
      Donor "3 0 Primary 2" "2 0 Primary 1" 1
    End
    It "checks $1 eligibility only on the first read and follows 3 -> 2 -> 1"
      views=("${@:2}")
      When call time_hook
      The status should be success
      The output should equal "shutdown 2"
      The contents of file "$TEST_DIR/log" should include "outcome=last-member waited=2 size=1"
    End
  End

  It "stops immediately outside Primary"
    views=("3 1 non-Primary")
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=not-primary"
  End

  It "stops on loss of Primary even if only one member remains"
    views=(3 2 "1 0 non-Primary")
    When call time_hook
    The status should be success
    The output should equal "shutdown 2"
    The contents of file "$TEST_DIR/log" should include "outcome=not-primary"
  End

  It "does not let a joiner wait"
    views=("3 0 Primary 1")
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=not-synced"
  End

  Context "when probes fail"
    Parameters
      last-member 5 error missing 3 bad error 1
      unreadable 2 error missing bad
      unreadable 3 3 missing "3 x" "3 0 Primary x"
      unreadable 4 3 2 error missing bad
    End
    It "counts only consecutive failed or malformed reads ($1 at $2 seconds)"
      views=("${@:3}")
      When call time_hook
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  It "reports an unreadable view when the first probe uses the entire budget"
    export GALERA_PRESTOP_MAX_WAIT_SECONDS=2
    views=(slow)
    When call time_hook
    The status should be success
    The output should equal "shutdown 2"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 2000
    The contents of file "$TEST_DIR/log" should include "outcome=unreadable waited=2 size=unknown"
    The path "$TEST_DIR/sleeps" should not be exist
  End

  It "keeps index 1 in a stable three-member view until the single deletion budget expires"
    views=("3 1")
    When call time_hook
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 15000
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving waited=15"
    The contents of file "$TEST_DIR/probes" should include "13:2"
    The contents of file "$TEST_DIR/probes" should include "14:1"
    The contents of file "$TEST_DIR/reads" should equal 15
  End

  It "times out at the original deadline when the view sticks at two members"
    views=(3 2)
    When call time_hook
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 15000
    The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=15 size=2"
    The contents of file "$TEST_DIR/probes" should include "14:1"
  End

  It "keeps the single deletion budget when a peer is evicted and the view grows again"
    views=(3 3 2 3)
    When call time_hook
    The status should be success
    The output should equal "shutdown 15"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 15000
    The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=15 size=3"
  End

  It "keeps room for a final probe when sleep repeatedly wakes 160 ms late"
    views=(3 2)
    wake_delay_ms=160
    When call time_hook
    The status should be success
    The output should equal "shutdown 14"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 14160
    The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=14 size=2"
  End

  Context "when the second successful probe finishes at or after the deadline"
    Parameters
      2 timeout 1000
      2 timeout 1001
      1 last-member 1000
      1 last-member 1001
    End
    It "reports $2 immediately for size $1 returned after $3 ms"
      export GALERA_PRESTOP_POLL_SECONDS=14
      views=(3 "$1")
      probe_ms[1]=$3
      When call time_hook
      The status should be success
      The output should equal "shutdown 15"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$((14000 + $3))"
      The contents of file "$TEST_DIR/reads" should equal 2
      The contents of file "$TEST_DIR/sleeps" should equal 14
      The contents of file "$TEST_DIR/log" should include "outcome=$2 waited=15 size=$1"
    End
  End

  It "stops immediately when the first shrink is observed at 14999 ms"
    export GALERA_PRESTOP_POLL_SECONDS=14
    views=(3 2 1)
    probe_ms[1]=999
    When call time_hook
    The status should be success
    The output should equal "shutdown 14"
    The contents of file "$TEST_DIR/shutdown_ms" should equal 14999
    The contents of file "$TEST_DIR/reads" should equal 2
    The contents of file "$TEST_DIR/sleeps" should equal 14
    The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=14 size=2"
  End

  Context "when peers have already left"
    Parameters
      1000
      1001
    End
    It "does not wait again when the probe started at 14 seconds takes $1 ms"
      export GALERA_PRESTOP_POLL_SECONDS=7
      views=(3 2)
      probe_ms[2]=$1
      When call time_hook
      The status should be success
      The output should equal "shutdown 15"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$((14000 + $1))"
      The contents of file "$TEST_DIR/probes" should include "14:1"
      The contents of file "$TEST_DIR/reads" should equal 3
      The contents of file "$TEST_DIR/log" should include "outcome=timeout waited=15 size=2"
    End
  End

  It "does not probe with only 999 milliseconds remaining"
    export GALERA_PRESTOP_POLL_SECONDS=14
    views=(3 2)
    probe_ms[0]=1
    When call time_hook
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
    When call time_hook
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
    When call time_hook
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
      When call time_hook
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  It "stops the second survivor immediately"
    views=("2 1")
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/log" should include "outcome=tail"
  End

  Context "when creating the shutdown marker"
    Parameters
      present
      missing
    End
    It "attempts the marker before SQL and handles a singleton immediately (marker $1)"
      if [[ $1 == missing ]]; then DATA_DIR="$TEST_DIR/absent"; fi
      When call time_hook
      The status should be success
      The output should equal "shutdown 0"
      The contents of file "$TEST_DIR/marker" should equal "$1"
      The contents of file "$TEST_DIR/log" should include "outcome=last-member"
      The path "$TEST_DIR/sleeps" should not be exist
    End
  End

  It "persists one timestamped outcome without credentials and keeps replication settings intact"
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should match pattern "galera-prestop at=????-??-??T??:??:??Z outcome=last-member waited=0 size=1 index=0 status=Primary state=4"
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should not include "$MARIADB_ROOT_PASSWORD"
    The contents of file ../scripts/galera-prestop.sh should not include "wsrep_on"
    The contents of file ../scripts/galera-prestop.sh should not include "wsrep_desync"
    The contents of file "$TEST_DIR/log" should not include "$MARIADB_ROOT_PASSWORD"
  End

  It "replaces an outcome symlink to a file without writing to its target"
    echo untouched > "$TEST_DIR/target"
    ln -s "$TEST_DIR/target" "$DATA_DIR/.galera-prestop-outcome"
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$TEST_DIR/target" should equal untouched
    The path "$DATA_DIR/.galera-prestop-outcome" should be file
    The path "$DATA_DIR/.galera-prestop-outcome" should not be symlink
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should include "outcome=last-member"
  End

  It "replaces an outcome symlink to a directory without moving files into it"
    mkdir "$TEST_DIR/logs"
    echo untouched > "$TEST_DIR/logs/keep"
    ln -s "$TEST_DIR/logs" "$DATA_DIR/.galera-prestop-outcome"
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The value "$(ls -A "$TEST_DIR/logs")" should equal keep
    The contents of file "$TEST_DIR/logs/keep" should equal untouched
    The path "$DATA_DIR/.galera-prestop-outcome" should be file
    The path "$DATA_DIR/.galera-prestop-outcome" should not be symlink
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should include "outcome=last-member"
  End

  It "leaves an existing outcome directory intact and removes temporary files"
    mkdir "$DATA_DIR/.galera-prestop-outcome"
    echo untouched > "$DATA_DIR/.galera-prestop-outcome/keep"
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The value "$(ls -A "$DATA_DIR/.galera-prestop-outcome")" should equal keep
    The contents of file "$DATA_DIR/.galera-prestop-outcome/keep" should equal untouched
    The value "$(find "$DATA_DIR" -name '.galera-prestop-outcome.*')" should equal ""
    The contents of file "$TEST_DIR/log" should include "outcome=last-member"
  End

  It "still logs and shuts down when the data directory is read-only"
    DATA_DIR="$TEST_DIR/readonly"
    mkdir -m 500 "$DATA_DIR"
    # A privileged test runner can bypass mode 0500.
    if [[ -w $DATA_DIR ]]; then mktemp() { return 1; }; fi
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The path "$DATA_DIR/.galera-prestop-outcome" should not be exist
    The contents of file "$TEST_DIR/log" should include "outcome=last-member"
  End

  It "cleans up a failed replacement and preserves the previous outcome"
    echo previous > "$DATA_DIR/.galera-prestop-outcome"
    mv() { echo "$2" > "$TEST_DIR/temp-path"; return 1; }
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should equal previous
    The contents of file "$TEST_DIR/temp-path" should include ".galera-prestop-outcome."
    The path "$(<"$TEST_DIR/temp-path")" should not be exist
  End

  It "falls back to a single stderr line if the log sink cannot be opened"
    export GALERA_PRESTOP_LOG_PATH=$TEST_DIR
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The error should match pattern "galera-prestop at=????-??-??T??:??:??Z outcome=last-member waited=0 size=1 index=0 status=Primary state=4"
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should include "outcome=last-member"
  End

  It "keeps a parseable result if the timestamp is unavailable"
    date() { return 1; }
    When call time_hook
    The status should be success
    The output should equal "shutdown 0"
    The contents of file "$DATA_DIR/.galera-prestop-outcome" should include "galera-prestop at=unknown outcome=last-member"
  End

  Context "with invalid overrides"
    Parameters
      no-peer-leaving 15 3
      timeout 15 3 2
      unreadable 2 error
    End
    It "falls back to default limits on invalid overrides ($1)"
      export GALERA_PRESTOP_FIRST_SHRINK_SECONDS=-1
      export GALERA_PRESTOP_MAX_WAIT_SECONDS=oops
      export GALERA_PRESTOP_READ_FAILURE_LIMIT=0
      export GALERA_PRESTOP_POLL_SECONDS=1.5
      views=("${@:3}")
      When call time_hook
      The status should be success
      The output should equal "shutdown $2"
      The contents of file "$TEST_DIR/log" should include "outcome=$1 waited=$2"
    End
  End

  Context "when overriding the wait limits"
    Parameters
      30 45 15
      15 60 15
      30 60 15
      5 60 5
    End
    It "caps a single deletion at $3 seconds with first=$1 and max_wait=$2"
      export GALERA_PRESTOP_FIRST_SHRINK_SECONDS=$1 GALERA_PRESTOP_MAX_WAIT_SECONDS=$2
      views=(3)
      When call time_hook
      The status should be success
      The output should equal "shutdown $3"
      The contents of file "$TEST_DIR/shutdown_ms" should equal "$(($3 * 1000))"
      The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving"
    End
  End

  It "charges two 3-second timeouts before the first successful read to the 15-second budget"
    views=(slow slow 3)
    When call time_hook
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
    When call time_hook
    The status should be success
    The output should equal "shutdown 2"
    The contents of file "$TEST_DIR/sleeps" should equal 2
    The contents of file "$TEST_DIR/log" should include "outcome=no-peer-leaving"
  End
End

Describe "parallel Galera preStop hooks"
  Include ../scripts/galera-prestop.sh

  setup_view() {
    MODEL_DIR=$(mktemp -d)
    echo "0 1 2" > "$MODEL_DIR/view"
  }
  cleanup_view() { rm -rf "${MODEL_DIR:?}"; }
  BeforeEach setup_view
  AfterEach cleanup_view

  timeout() { shift; "$@"; }
  mariadb() {
    local view i
    read -ra view < "$MODEL_DIR/view"
    for i in "${!view[@]}"; do
      if [[ ${view[i]} == "$member" ]]; then
        printf 'wsrep_cluster_status\tPrimary\nwsrep_cluster_size\t%s\n' "${#view[@]}"
        printf 'wsrep_local_index\t%s\nwsrep_local_state\t4\n' "$i"
        return 0
      fi
    done
    return 1
  }
  stop_member() {
    local member=$1 view
    DATA_DIR="$MODEL_DIR/$member" GALERA_PRESTOP_LOG_PATH="$MODEL_DIR/$member/log" main || return 1
    read -ra view < "$MODEL_DIR/view"
    # Record every call against the live view before simulating the leave delay.
    echo "$member:${view[*]}" >> "$MODEL_DIR/calls"
    [[ ${view[-1]} == "$member" ]] || return 1
    sleep 0.1
    unset 'view[-1]'
    echo "${view[*]}" > "$MODEL_DIR/next"
    mv "$MODEL_DIR/next" "$MODEL_DIR/view"
  }

  stop_all() {
    local member pid start pids=()
    local MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=""
    local GALERA_PRESTOP_POLL_SECONDS=1 GALERA_PRESTOP_FIRST_SHRINK_SECONDS=15 GALERA_PRESTOP_MAX_WAIT_SECONDS=15
    start=$(_now_ms)
    for member in 0 1 2; do
      mkdir "$MODEL_DIR/$member"
      stop_member "$member" &
      pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" || return 1; done
    (( $(_now_ms) - start < 10000 ))
  }

  It "shuts down only the current tail in each shared view within ten seconds"
    When call stop_all
    The status should be success
    The contents of file "$MODEL_DIR/calls" should equal "$(printf '2:0 1 2\n1:0 1\n0:0')"
    The contents of file "$MODEL_DIR/view" should equal ""
    The contents of file "$MODEL_DIR/2/.galera-prestop-outcome" should include "outcome=tail "
    The contents of file "$MODEL_DIR/1/.galera-prestop-outcome" should include "outcome=tail "
    The contents of file "$MODEL_DIR/0/.galera-prestop-outcome" should include "outcome=last-member "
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
