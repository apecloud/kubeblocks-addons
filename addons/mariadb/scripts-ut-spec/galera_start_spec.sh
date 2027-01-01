# shellcheck shell=bash

Describe "galera-start.sh"
  setup() {
    TEST_DIR=$(mktemp -d)
    unset DATA_DIR
    export DATA_MOUNT="$TEST_DIR"
    export GALERA_PROC_ROOT="$TEST_DIR/proc"
    export GALERA_STOP_FLAG="$TEST_DIR/stop"
    SOCK="$TEST_DIR/mysqld.sock"
    unset GALERA_SELF_HEAL_TERM_GRACE_SECONDS
    export POD_NAME="mdb-galera-mariadb-1"
    export MARIADB_ROOT_USER="root"
    export MARIADB_ROOT_PASSWORD="secret"
    export PEER_FQDNS="mdb-galera-mariadb-0.headless.demo.svc.cluster.local,mdb-galera-mariadb-1.headless.demo.svc.cluster.local"
    mkdir -p "${DATA_MOUNT}/data"
  }
  BeforeEach "setup"

  cleanup() {
    rm -rf "${TEST_DIR}"
    unset DATA_MOUNT POD_NAME MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD PEER_FQDNS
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

  It "runs the full layered Galera script directly and forwards only the legacy entrypoint"
    check_entrypoints() {
      helm template mariadb .. -s templates/cmpd-galera.yaml | ruby -ryaml -e '
        cmpd = YAML.safe_load(STDIN.read)
        abort unless cmpd["kind"] == "ComponentDefinition"
        db = cmpd.dig("spec", "runtime", "containers").find { |c| c["name"] == "mariadb" }
        abort unless db["command"] == ["bash", "-c", "/scripts/galera-start-layered.sh"]
      ' || return 1
      helm template mariadb .. -s templates/configmap-scripts-galera.yaml | ruby -ryaml -e '
        cm = YAML.safe_load(STDIN.read)
        abort unless cm["kind"] == "ConfigMap" && cm.dig("metadata", "name") == "mariadb-galera-scripts"
        data = cm.fetch("data")
        abort unless data["galera-start-layered.sh"] == File.read(ARGV.fetch(0), encoding: "UTF-8").chomp
        abort unless data["galera-start.sh"] == "#!/bin/bash\nexec /scripts/galera-start-layered.sh \"$@\""
      ' "$(script_file)"
    }
    When run check_entrypoints
    The status should be success
  End

  It "keeps a legacy DATA_DIR as both mount and engine directory"
    export DATA_DIR="$TEST_DIR"
    unset DATA_MOUNT
    When run "$BASH" -c '__SOURCED__=1 source "$1"; echo "$DATA_MOUNT"; engine_data_dir' _ "$(script_file)"
    The status should be success
    The line 1 should equal "$TEST_DIR"
    The line 2 should equal "$TEST_DIR"
  End

  write_grastate() {
    cat > "${DATA_MOUNT}/data/grastate.dat" <<EOF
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
          *" mariadb "*)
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
        The contents of file "${DATA_MOUNT}/data/grastate.dat" should include "safe_to_bootstrap: 0"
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
          printf '%s\n' "$1" "$2" > "${DATA_MOUNT}/data/grastate.dat"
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
        printf 'seqno:\t 7 \t\nsafe_to_bootstrap:\t 1 \t\n' > "${DATA_MOUNT}/data/grastate.dat"
        _any_peer_alive() { return 1; }

        When call should_bootstrap
        The status should be success
        The output should include "will bootstrap"
      End

      It "accepts spaces and tabs around ordinary join values"
        printf 'seqno:\t -1 \t\nsafe_to_bootstrap:\t 0 \t\n' > "${DATA_MOUNT}/data/grastate.dat"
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
      The contents of file "$TEST_DIR/recover.args" should include "--user=mysql --datadir=$DATA_MOUNT/data --wsrep-cluster-address=gcomm:// --wsrep-recover"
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
      report_file="$DATA_MOUNT/.galera-prestop-outcome"
      line="galera-prestop at=2026-01-01T00:00:00Z outcome=tail waited=0 size=3 index=2 status=Primary state=4"
      touch "$DATA_MOUNT/.galera-shutting-down"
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
      The path "$DATA_MOUNT/.galera-bootstrap-pending" should be file
    End

    It "limits the previous outcome to the first 512 bytes"
      printf -v padded '%s%0512d' "$line" 0
      echo "$padded" > "$report_file"
      When call report_and_capture
      The status should be success
      The output should equal "Galera previous preStop: ${padded:0:512}"
      The path "$DATA_MOUNT/.galera-bootstrap-pending" should be file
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
        The path "$DATA_MOUNT/.galera-bootstrap-pending" should be file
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
        The path "$DATA_MOUNT/.galera-bootstrap-pending" should be file
      End
    End
  End

  It "rejects a flat volume before creating layered Galera directories"
    dir="$TEST_DIR/flat"
    mkdir -p "$dir/mysql"
    unset DATA_DIR
    export DATA_MOUNT="$dir"
    When run "$BASH" "$(script_file)"
    The status should equal 1
    The stderr should include "Legacy flat data found"
    The stderr should not include "restore a backup"
    The path "$dir/data" should not be exist
    The path "$dir/log" should not be exist
    The path "$dir/binlog" should not be exist
    The path "$dir/tmp" should not be exist
  End

  It "keeps the flat datadir for legacy Galera components"
    dir="$TEST_DIR/flat"
    mkdir -p "$dir/mysql"
    printf 'uuid: 00000000-0000-0000-0000-000000000000\nseqno: -1\nsafe_to_bootstrap: 0\n' > "$dir/grastate.dat"
    start_legacy() {
      "$BASH" -s -- "$(script_file)" "$dir" <<'LEGACY'
unset DATA_MOUNT
export DATA_DIR="$2" POD_NAME=mdb-galera-mariadb-0
__SOURCED__=1 source "$1"
chown() { :; }
_any_peer_alive() { return 1; }
sleep() { if [ "${BASH_SUBSHELL:-0}" -gt 0 ]; then exit 0; fi; }
_run_mariadbd() { wait; printf '<%s>\n' "$@"; }
main
LEGACY
    }
    When run start_legacy
    The status should be success
    The stderr should not include "Legacy flat data found"
    The output should include "<--datadir=$dir>"
    The path "$dir/data" should not be exist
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
_run_mariadbd() { wait; echo "$*" > "$DATA_MOUNT/args"; }
main
JOINER
    }
    When run start_joiner
    The status should be success
    The output should include "Joining Galera cluster"
    The contents of file "$DATA_MOUNT/args" should include "--wsrep-cluster-address=gcomm://mdb-galera-mariadb-0"
    The contents of file "$DATA_MOUNT/args" should include "--datadir=$DATA_MOUNT/data"
    The contents of file "$DATA_MOUNT/args" should include "--tmpdir=$DATA_MOUNT/tmp"
    The contents of file "$DATA_MOUNT/args" should not include "--wsrep-new-cluster"
  End

  It "clears stale probe markers before shutdown evidence capture fails"
    touch "$DATA_MOUNT/.galera-role" "$DATA_MOUNT/.galera-synced" "$DATA_MOUNT/.galera-shutting-down"
    When run "$BASH" -c '
      __SOURCED__=1 source "$1"
      setup_data_dir() { :; }
      mv() { return 1; }
      main
    ' bash "$(script_file)"
    The status should be failure
    The stderr should include "could not promote graceful-shutdown marker"
    The path "$DATA_MOUNT/.galera-role" should not be exist
    The path "$DATA_MOUNT/.galera-synced" should not be exist
    The path "$DATA_MOUNT/.galera-shutting-down" should be exist
  End

  It "exits on TERM while waiting for Primary without starting mariadbd"
    wait_and_stop() {
      "$BASH" -s -- "$(script_file)" <<'SUPERVISOR'
__SOURCED__=1 source "$1"
GALERA_PRIMARY_PEER_WAIT_SECONDS=6
setup_data_dir() { :; }
should_bootstrap() { return 1; }
_any_peer_alive() { return 1; }
_run_mariadbd() { : > "$DATA_MOUNT/started"; }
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
    The output should include "exit 143"
    The path "$DATA_MOUNT/started" should not be exist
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
          ibdata1|ib_logfile0) echo "3 -> $DATA_MOUNT/data/$fixture"; echo '4 -> /dev/null' ;;
          *) echo '3 -> /dev/null' ;;
        esac
      }
    }
    BeforeEach setup_socketless

    It "clears a stale SST marker before the watcher and allows socketless self-heal"
      start_then_heal() {
        : > "$DATA_MOUNT/data/sst_in_progress"
        setup_data_dir() { :; }
        # Stop main before it forks the watcher or calls should_bootstrap.
        remove_stale_galera_sst_auth() { return 1; }
        ( main ) && return 1
        _restart_mariadbd_for_self_heal "mariadbd running without socket" socketless
      }
      When call start_then_heal
      The status should be success
      The path "$DATA_MOUNT/data/sst_in_progress" should not be exist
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
            sst-file) : > "$DATA_MOUNT/data/sst_in_progress" ;;
            sst-process) : > "$TEST_DIR/sst-process" ;;
            preStop) : > "$DATA_MOUNT/.galera-shutting-down" ;;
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
      export DATA_MOUNT="${GUARD_DIR}"
      mkdir -p "$DATA_MOUNT/data"
      KILL_COUNT_FILE="${GUARD_DIR}/kills"
      : > "${KILL_COUNT_FILE}"
      _mariadbd_pids() { echo 4242; }
      kill() {
        if [ "$1" != -0 ]; then echo "$1" >> "$KILL_COUNT_FILE"; fi
      }
      sleep() { :; }
    }
    cleanup_guard() { rm -rf "${GUARD_DIR}"; unset DATA_MOUNT; }
    BeforeEach setup_guard
    AfterEach cleanup_guard

    It "does not kill mariadbd while a graceful shutdown is in progress"
      touch "${DATA_MOUNT}/.galera-shutting-down"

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
        if [ "$1" = preStop ]; then marker="$DATA_MOUNT/.galera-shutting-down"; fi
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
      touch "${DATA_MOUNT}/.galera-synced"
      touch "${DATA_MOUNT}/.galera-role"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"

      When call _clear_stale_markers_on_start
      The status should be success
      The path "${DATA_MOUNT}/.galera-synced" should not be exist
      The path "${DATA_MOUNT}/.galera-role" should not be exist
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
    End

    It "atomically promotes the prior shutdown marker into retry-pending bootstrap authority"
      touch "${DATA_MOUNT}/.galera-shutting-down"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_MOUNT}/.galera-shutting-down" should not be exist
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
    End

    It "recaptures retry-pending bootstrap authority after an earlier launch failure"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
    End

    It "collapses a retried preStop marker while preserving retry-pending authority"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"
      touch "${DATA_MOUNT}/.galera-shutting-down"

      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "1"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
      The path "${DATA_MOUNT}/.galera-shutting-down" should not be exist
    End

    It "fails closed when a retried preStop marker cannot be collapsed"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"
      touch "${DATA_MOUNT}/.galera-shutting-down"
      rm() { return 1; }

      When call _capture_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "could not collapse duplicate graceful-shutdown marker"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
      The path "${DATA_MOUNT}/.galera-shutting-down" should be exist
    End

    It "records no prior graceful shutdown when the marker is absent"
      When call _capture_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
    End

    It "preserves retry-pending authority across a failed launch and re-elects on the next container attempt"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 9 1
      touch "${DATA_MOUNT}/.galera-shutting-down"
      timeout() {
        case "$*" in
          *" bash -c "*) return 124 ;;
        esac
        return 1
      }
      capture_elect_fail_and_retry() {
        _capture_prior_graceful_shutdown_evidence && should_bootstrap || return 1
        [ -e "${DATA_MOUNT}/.galera-bootstrap-pending" ] || return 1
        GALERA_PRIOR_GRACEFUL_SHUTDOWN=0
        _capture_prior_graceful_shutdown_evidence && should_bootstrap
      }

      When call capture_elect_fail_and_retry
      The status should be success
      The output should include "safe_to_bootstrap=1 and prior graceful-shutdown marker present"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
    End

    It "completes retry-pending authority after positive Primary convergence"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1

      When call _complete_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should not be exist
    End

    It "fails closed when retry-pending authority disappears before convergence"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1

      When call _complete_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "disappeared before Primary convergence"
    End

    It "retries later when converged authority cannot yet be removed"
      touch "${DATA_MOUNT}/.galera-bootstrap-pending"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=1
      rm() { return 1; }

      When call _complete_prior_graceful_shutdown_evidence
      The status should be failure
      The stderr should include "could not complete"
      The path "${DATA_MOUNT}/.galera-bootstrap-pending" should be exist
    End

    It "leaves the filesystem untouched when no prior marker was captured"
      GALERA_PRIOR_GRACEFUL_SHUTDOWN=0

      When call _complete_prior_graceful_shutdown_evidence
      The status should be success
      The variable GALERA_PRIOR_GRACEFUL_SHUTDOWN should equal "0"
    End

    It "keeps retry authority through both supervisor call sites and completes it only in the Primary watcher branch"
      When run sh -c '
        f="$(printf "%s/addons/mariadb/scripts/galera-start.sh" "'"${SHELLSPEC_CWD:?}"'")"
        setup=$(grep -n "^  setup_data_dir$" "$f" | tail -1 | cut -d: -f1)
        report=$(grep -n "^  _report_previous_prestop_outcome$" "$f" | tail -1 | cut -d: -f1)
        capture=$(grep -n "^  _capture_prior_graceful_shutdown_evidence$" "$f" | tail -1 | cut -d: -f1)
        election=$(grep -n "^  if should_bootstrap; then$" "$f" | tail -1 | cut -d: -f1)
        primary=$(grep -n "if \[ \"\${STATE}\" = \"4\" \] && \[ \"\${CLUSTER_STATUS}\" = \"Primary\" \]; then" "$f" | head -1 | cut -d: -f1)
        complete=$(grep -n "^        _complete_prior_graceful_shutdown_evidence" "$f" | head -1 | cut -d: -f1)
        run_first=$(grep -n "^[[:space:]]*_run_mariadbd " "$f" | head -1 | cut -d: -f1)
        run_last=$(grep -n "^[[:space:]]*_run_mariadbd " "$f" | tail -1 | cut -d: -f1)
        test -n "$setup" && test -n "$report" && test -n "$capture" && test -n "$election" \
          && test "$setup" -lt "$report" && test "$report" -lt "$capture" \
          && test -n "$primary" && test -n "$complete" \
          && test -n "$run_first" && test -n "$run_last" \
          && test "$capture" -lt "$primary" \
          && test "$primary" -lt "$complete" \
          && test "$complete" -lt "$election" \
          && test "$election" -lt "$run_first" \
          && test "$run_first" -lt "$run_last" \
          && ! sed -n "/local bootstrap_mode=0/,\$p" "$f" | grep -q "_complete_prior_graceful_shutdown_evidence"
      '
      The status should be success
    End
  End

  Describe "wsrep_sst_auth is not persisted (H11)"
    # rsync SST does not use wsrep_sst_auth; writing it to DATA_MOUNT (a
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
      When call script_contains "rm -f \"\${DATA_MOUNT}/.galera-sst-auth.cnf\""
      The status should be success
      The output should include ".galera-sst-auth.cnf"
    End

    It "deletes an existing stale credential and verifies absence"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_MOUNT}/.galera-sst-auth.cnf"

      When call remove_stale_galera_sst_auth
      The status should be success
      The path "${DATA_MOUNT}/.galera-sst-auth.cnf" should not be exist
    End

    It "fails startup when deletion of the stale credential fails"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_MOUNT}/.galera-sst-auth.cnf"
      rm() {
        return 1
      }

      When call remove_stale_galera_sst_auth
      The status should be failure
      The stderr should include "failed to delete stale SST credential"
      The path "${DATA_MOUNT}/.galera-sst-auth.cnf" should be exist
    End

    It "fails startup when deletion reports success but readback still finds the credential"
      printf '%s\n' "wsrep_sst_auth=root:secret" > "${DATA_MOUNT}/.galera-sst-auth.cnf"
      rm() {
        return 0
      }

      When call remove_stale_galera_sst_auth
      The status should be failure
      The stderr should include "still exists after deletion"
      The path "${DATA_MOUNT}/.galera-sst-auth.cnf" should be exist
    End
  End
End
