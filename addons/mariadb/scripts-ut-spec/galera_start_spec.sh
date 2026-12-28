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

  # The client receives the -e query last. Return only quoted names in
  # SHOW STATUS LIKE / IN, even if the fixture has a complete view.
  filter_status() {
    awk -v sql="$1" -v omit="${2:-}" '
      $1 != omit && index(sql, "\047" $1 "\047") { print }
    '
  }

  It "does not supply a view ID or UUID omitted from the SQL query"
    filtered() {
      printf 'wsrep_cluster_status\tPrimary\nwsrep_cluster_conf_id\t5\nwsrep_cluster_state_uuid\t%s\n' "$uuid" |
        filter_status "SHOW STATUS WHERE Variable_name IN ('wsrep_cluster_status');"
    }
    When call filtered
    The status should be success
    The output should equal "$(printf 'wsrep_cluster_status\tPrimary')"
  End

  # Both probes use the real membership logic. Only the client calls are faked.
  fake_timeout() {
    case "$*" in
      "-s KILL 60 mariadbd --user=mysql --datadir=$DATA_DIR --wsrep-recover")
        echo recovery >> "$TEST_DIR/calls"
        printf '%s\n' "${recovery-WSREP: Recovered position: $uuid:9}" >&2
        return "${recover_rc:-0}" ;;
      "3 bash -c "*) [ "${first_status:-non-Primary}" != uncertain ] ;;
      "5 mariadb "*"-P3306 --ssl=0"*"WHERE Variable_name IN ("*)
        echo recheck >> "$TEST_DIR/calls"
        [ "${last_status:-non-Primary}" != uncertain ] || return 124
        printf 'wsrep_cluster_status\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_last_committed\t%s\n' \
          "${last_status:-non-Primary}" "${peer_uuid-$uuid}" "${committed-9}" |
          filter_status "${!#}" "${omit_recheck:-}" ;;
      "5 mariadb "*"SHOW STATUS LIKE "*)
        echo probe >> "$TEST_DIR/calls"
        printf 'wsrep_cluster_status\t%s\n' "${first_status:-non-Primary}" | filter_status "${!#}" ;;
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
    Context "when a peer status query fails after printing a result"
      timeout() {
        if [ "$2" != mariadb ]; then fake_timeout "$@"; return; fi
        # Only the first query sees the Primary. Later attempts time out.
        if [ "$first_status" = Primary ] && [ -f "$TEST_DIR/calls" ]; then return 124; fi
        fake_timeout "$@"
        return "$probe_rc"
      }

      Parameters:value 1 124
      It "keeps a Primary observation when the client exits $1"
        probe_rc=$1
        first_status=Primary
        When call _any_peer_alive
        The status should be success
        The variable GALERA_PEER_OBSERVATION should equal primary
        The output should include "wsrep_cluster_status=Primary"
      End

      It "discards a non-Primary response and retries when the client exits $1"
        probe_rc=$1
        first_status=non-Primary
        When call _any_peer_alive
        The status should be success
        The variable GALERA_PEER_OBSERVATION should equal uncertain
        The output should include "unreadable after retries"
        The contents of file "$TEST_DIR/calls" should equal "$(printf 'probe\nprobe\nprobe')"
      End

      It "joins and keeps the direct grant revoked when a Primary query exits $1"
        probe_rc=$1
        first_status=Primary
        write_grastate 9 1
        touch "$shutdown"
        When call restart
        The status should eq 1
        The variable GALERA_BOOTSTRAP_CATEGORY should equal direct
        The output should include "will join existing cluster"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
        The contents of file "$pending" should equal "$(record 9 0 1)"
      End
    End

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

  It "counts a short name and FQDN just once in a three-replica cluster"
    COMPONENT_REPLICAS=3
    POD_NAME=pod-0
    PEER_FQDNS='pod-1, POD-1.headless.ns.svc.cluster.local, .invalid'
    When call _any_peer_alive quiet
    The status should be success
    The variable GALERA_PEER_OBSERVATION should equal uncertain
    The contents of file "$TEST_DIR/calls" should equal probe
  End

  Describe "single-replica membership"
    Parameters
      non-Primary pod-0 ' POD-0.headless.ns.svc.cluster.local ' non-primary 1
      non-Primary pod-0 '' uncertain 0
      non-Primary pod-0 pod-1 uncertain 0
      non-Primary pod-0 pod-0,pod-1 uncertain 0
      non-Primary '' pod-0 uncertain 0
      Primary pod-0 pod-0,pod-1 primary 0
    End
    It "classifies $2 in [$3] with $1 as $4"
      COMPONENT_REPLICAS=1
      first_status=$1
      POD_NAME=$2
      PEER_FQDNS=$3
      When call _any_peer_alive quiet
      The status should eq "$5"
      The variable GALERA_PEER_OBSERVATION should equal "$4"
      if [ "$4" = primary ]; then
        The output should include "wsrep_cluster_status=Primary"
      elif [ "$4" = non-primary ]; then
        The path "$TEST_DIR/calls" should not be exist
      fi
    End
  End

  Describe "position recheck membership"
    Parameters
      3 pod-1
      3 pod-1,pod-1.svc
      1 ''
      1 pod-0,pod-1
      1 pod-0.svc
    End
    It "checks $1 replicas against [$2] before any SQL"
      COMPONENT_REPLICAS=$1
      POD_NAME=pod-0
      PEER_FQDNS=$2
      When call _verify_peers_non_primary_and_not_ahead "$uuid" 9
      if [ "$2" = pod-0.svc ]; then
        The status should be success
        The variable GALERA_PEER_OBSERVATION should equal non-primary
      else
        The status should eq 1
        The variable GALERA_PEER_OBSERVATION should equal uncertain
        The output should include "membership uncertain"
      fi
      The path "$TEST_DIR/calls" should not be exist
    End
  End

  Describe "diagnostic recovery"
    Parameters:value 1 124 137
    It "discards partial output on exit $1 and refuses unsafe bootstrap"
      POD_NAME=pod-0
      write_grastate 7 0
      recover_rc=$1
      recovery="WSREP: Recovered position: $uuid:7"
      When call should_bootstrap
      The status should eq 1
      The output should include "wsrep-recover: seqno=unknown"
      The output should include "Galera bootstrap refused:"
      The contents of file "$TEST_DIR/calls" should include recovery
      The variable GALERA_BOOTSTRAP_DEFER_REASON should include "latest seqno"
    End
  End

  Describe "should_bootstrap()"
    It "refuses pod-0 crash recovery bootstrap when local grastate is not safe"
      POD_NAME="mdb-galera-mariadb-0"
      write_grastate 7 0
      _any_peer_alive() {
        return 1
      }
      recovery="WSREP: Recovered position: $uuid:7,0-1-42"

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
      recovery="WSREP: Recovered position: $uuid:44"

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
      recovery="WSREP: Recovered position: $uuid:7"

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
      The stderr should include "could not durably remove $shutdown"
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
      The stderr should include "could not persist bootstrap authority"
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

  Describe "direct bootstrap membership"
    Parameters
      1 pod-0 ''                uncertain   refuse
      1 pod-0 pod-1             uncertain   refuse
      1 pod-0 pod-0,pod-1       uncertain   refuse
      1 pod-0 pod-0,pod-1       non-Primary refuse
      1 ''    pod-0             non-Primary refuse
      1 pod-0 pod-0,pod-1       Primary     join
      3 pod-0 ''                uncertain   refuse
      3 pod-0 pod-0,pod-1       uncertain   refuse
      3 pod-0 pod-0,pod-1,pod-2 uncertain   bootstrap
      1 pod-0 pod-0.svc         uncertain   bootstrap
    End
    It "chooses $5 for $1 replicas, self [$2], peers [$3] and $4 status"
      COMPONENT_REPLICAS=$1
      POD_NAME=$2
      PEER_FQDNS=$3
      first_status=$4
      write_grastate 9 1
      touch "$shutdown"
      When call restart
      The variable GALERA_BOOTSTRAP_CATEGORY should equal direct
      case "$5" in
        refuse)
          The status should eq 1
          The output should include "Galera bootstrap refused:"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should include "peer membership uncertain"
          The contents of file "$pending" should equal "$(record 9 0 0)" ;;
        join)
          The status should eq 1
          The output should include "will join existing cluster"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
          The contents of file "$pending" should equal "$(record 9 0 1)" ;;
        bootstrap)
          The status should be success
          The output should include "will bootstrap"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
          The contents of file "$pending" should equal "$(record 9 0 0)" ;;
      esac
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
    The stderr should include "could not persist bootstrap authority"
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

  Describe "preStop during a markerless restart"
    Parameters
      interrupted 1 'peer reachability uncertain'
      joined      1 'peer reachability uncertain'
      uncertain   0 'peer reachability uncertain'
      mismatch    0 'local recovered position unproven or mismatched'
      recheck     0 'remote position or membership uncertain'
      ahead       1 'remote position ahead or UUID differs'
      different   1 'remote position ahead or UUID differs'
    End
    It "requires verification on the next restart after $1"
      write_grastate 9 1
      scenario=$1
      case "$scenario" in
        joined) first_status=Primary ;;
        uncertain) first_status=uncertain ;;
        mismatch) recovery="WSREP: Recovered position: $uuid:8" ;;
        recheck) last_status=uncertain ;;
        ahead) committed=10 ;;
        different) peer_uuid=$other ;;
      esac
      two_generations() {
        # Inject preStop only in the first container, at the failing operation.
        (
          timeout() {
            case "$scenario:$1:${!#}" in
              interrupted:3:*) touch "$shutdown"; exit 42 ;;
              joined:3:*|uncertain:3:*|mismatch:-s:*|*:5:*wsrep_last_committed*) touch "$shutdown" ;;
            esac
            fake_timeout "$@"
          }
          restart
          rc=$?
          [ "$GALERA_BOOTSTRAP_CATEGORY" = none ] || exit 3
          if [ "$scenario" = joined ]; then
            [ -z "${GALERA_BOOTSTRAP_DEFER_REASON+x}" ] || exit 4
          else
            [ "$GALERA_BOOTSTRAP_DEFER_REASON" = "$expected_reason" ] || exit 5
          fi
          exit "$rc"
        )
        first_rc=$?
        [ -f "$shutdown" ] || return 2
        first_record=$(cat "$pending" 2>/dev/null || :)
        case "$scenario" in
          interrupted|joined) first_status=uncertain ;;
        esac
        restart
      }
      expected_reason=$3
      When call two_generations
      The status should eq 1
      The output should include "Galera bootstrap refused: reason=$3"
      if [ "$scenario" = interrupted ]; then
        The variable first_rc should eq 42
      else
        The variable first_rc should eq 1
      fi
      if [ "$scenario" = joined ]; then
        The output should include "will join existing cluster"
      fi
      The variable first_record should equal "$(record 9 1 "$2")"
      The variable GALERA_BOOTSTRAP_CATEGORY should equal verify
      The variable GALERA_BOOTSTRAP_DEFER_REASON should equal "$3"
      The path "$shutdown" should not be exist
    End
  End

  It "blocks a markerless restart before probing if suspension cannot be persisted"
    write_grastate 9 1
    mv() { return 1; }
    _any_peer_alive() { echo probe >> "$TEST_DIR/calls"; return 1; }
    When call restart
    The status should eq 1
    The variable GALERA_BOOTSTRAP_CATEGORY should equal none
    The variable GALERA_BOOTSTRAP_DEFER_REASON should equal "failed to persist suspended bootstrap authority before peer probe"
    The output should include "Galera bootstrap refused:"
    The stderr should include "could not persist bootstrap authority"
    The path "$TEST_DIR/calls" should not be exist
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
      case "$fault" in
        truncate|original)
          The stderr should include "could not suspend bootstrap authority"
          ;;
        directory)
          The stderr should include "could not sync bootstrap authority directory"
          ;;
        *)
          The stderr should include "could not persist bootstrap authority"
          ;;
      esac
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
      The stderr should include "could not sync bootstrap authority directory"
      if [ "$scenario" = rollback-failure ]; then
        The stderr should include "could not persist bootstrap authority"
      fi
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
    The stderr should include "could not sync bootstrap authority directory"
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
      primary uncertain ahead different zero missing negative omitted-uuid omitted-position initial-incomplete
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
        omitted-uuid) omit_recheck=wsrep_cluster_state_uuid ;;
        omitted-position) omit_recheck=wsrep_last_committed ;;
        initial-incomplete) COMPONENT_REPLICAS=3 ;;
      esac
      When call should_bootstrap
      The status should be failure
      if [ "$2" = initial-incomplete ]; then
        The contents of file "$TEST_DIR/calls" should equal probe
      else
        The contents of file "$TEST_DIR/calls" should include recheck
      fi
      if [ "$2" = primary ]; then
        The output should include "join"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should be undefined
      else
        The output should include "Galera bootstrap refused:"
        The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
      fi
      case "$2" in
        primary|ahead|different)
          The contents of file "$pending" should equal "$(record 9 1 1)" ;;
        *)
          The contents of file "$pending" should equal "$(record 9 1 0)" ;;
      esac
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

  Describe "main startup order"
    Parameters
      pod-0 direct    'clear capture watcher bootstrap' 0
      pod-1 direct    'clear capture watcher bootstrap' 0
      pod-0 verify    'clear capture recovery watcher bootstrap' 0
      pod-1 verify    'clear capture recovery watcher bootstrap' 0
      pod-0 join      'clear capture watcher join' 0
      pod-1 wait      'clear capture wait watcher join' 0
      pod-1 wait-fail 'clear capture wait' 1
      pod-0 clear-fail 'clear' 1
      pod-0 capture-fail 'clear capture' 1
      pod-0 crash     'clear capture' 1
      pod-1 crash     'clear capture' 1
      pod-0 uncertain 'clear capture' 1
      pod-1 uncertain 'clear capture' 1
      pod-1 revoked   'clear capture' 1
      pod-1 mismatch  'clear capture recovery' 1
    End
    It "runs $3 for $1 on $2"
      POD_NAME=$1
      PEER_FQDNS=pod-0,pod-1
      scenario=$2
      order="$TEST_DIR/order"
      write_grastate 9 1
      touch "$DATA_DIR/.galera-role" "$DATA_DIR/.galera-synced"
      case "$scenario" in
        crash) write_grastate -1 1 ;;
        wait|wait-fail|join) write_grastate 9 0 ;;
        mismatch) recovery="" ;;
      esac
      setup_data_dir() { echo setup >> "$order"; }
      _report_previous_prestop_outcome() { echo report >> "$order"; }
      _capture_prior_graceful_shutdown_evidence() {
        echo capture >> "$order"
        case "$scenario" in
          capture-fail) return 1 ;;
          direct) GALERA_BOOTSTRAP_CATEGORY=direct; record 9 0 0 > "$pending" ;;
          verify|uncertain|mismatch) GALERA_BOOTSTRAP_CATEGORY=verify; record 9 1 0 > "$pending" ;;
          revoked) GALERA_BOOTSTRAP_CATEGORY=revoked; record 9 1 1 > "$pending" ;;
          *) GALERA_BOOTSTRAP_CATEGORY=none ;;
        esac
      }
      rm() {
        if [[ $* = *".galera-synced"* ]]; then
          echo clear >> "$order"
          [ "$scenario" != clear-fail ] || return 1
        fi
        command rm "$@"
      }
      _any_peer_alive() {
        if [ -e "$DATA_DIR/.galera-role" ] || [ -e "$DATA_DIR/.galera-synced" ]; then
          echo stale >> "$order"
        fi
        case "$scenario" in
          join) GALERA_PEER_OBSERVATION=primary ;;
          uncertain) GALERA_PEER_OBSERVATION=uncertain ;;
          *) return 1 ;;
        esac
      }
      timeout() {
        if [ "$1" = -s ]; then echo recovery >> "$order"; fi
        fake_timeout "$@"
      }
      _wait_for_primary_peer() { echo wait >> "$order"; [ "$scenario" != wait-fail ]; }
      _start_galera_watcher() { echo watcher >> "$order"; }
      _run_mariadbd() {
        [[ $1 = --wsrep-cluster-address=* ]] || return 2
        if [[ $* = *--wsrep-new-cluster* ]]; then echo bootstrap; else echo join; fi >> "$order"
      }
      run_main() { main >/dev/null || return 1; }
      When run run_main
      The status should eq "$4"
      The contents of file "$order" should equal "$(printf '%s\n' setup report $3)"
      if [ "$scenario" != clear-fail ]; then
        The path "$DATA_DIR/.galera-role" should not be exist
        The path "$DATA_DIR/.galera-synced" should not be exist
      fi
    End
  End

  It "prevents roleProbe and memberJoin from reporting a fresh primary after capture fails"
    write_grastate -1 1
    record 9 0 0 > "$pending"
    echo primary > "$DATA_DIR/.galera-role"
    touch "$DATA_DIR/.galera-synced"
    setup_data_dir() { :; }
    _fsync_path() { return 1; }
    _start_galera_watcher() { touch "$TEST_DIR/started"; }
    _run_mariadbd() { touch "$TEST_DIR/started"; }
    start_and_probe() {
      local scripts="${SHELLSPEC_CWD:?}/addons/mariadb/scripts"
      start_rc=0 role_rc=0 join_rc=0
      ( main ) || start_rc=$?
      role_output=$(sh "$scripts/galera-roleprobe.sh" 2>/dev/null) || role_rc=$?
      join_output=$(sh "$scripts/galera-member-join.sh" 2>/dev/null) || join_rc=$?
    }
    When call start_and_probe
    The status should be success
    The stderr should include "could not suspend bootstrap authority"
    The variable start_rc should eq 1
    The path "$TEST_DIR/started" should not be exist
    The variable role_rc should eq 1
    The variable role_output should not include "primary"
    The variable join_rc should eq 1
    The variable join_output should not include "Member join complete"
  End

  Describe "wsrep query credentials"
    setup_credentials() {
      unset MYSQL_PWD
      MARIADB_ROOT_PASSWORD='-test $* !&?'
    }
    BeforeEach setup_credentials

    check_credentials() {
      local arg
      for arg in "$@"; do
        case "$arg" in
          -p*|--password*|*"$MARIADB_ROOT_PASSWORD"*) return 1 ;;
        esac
      done
      [ "${MYSQL_PWD:-}" = "$MARIADB_ROOT_PASSWORD" ]
    }

    It "passes the password only in the environment of the position recheck"
      timeout() {
        [ "$1 $2" = "5 mariadb" ] && check_credentials "$@" || return 1
        fake_timeout "$@"
      }
      When call _verify_peers_non_primary_and_not_ahead "$uuid" 9
      The status should be success
      The contents of file "$TEST_DIR/calls" should equal recheck
      The variable MYSQL_PWD should be undefined
    End

    It "scopes the password to local and remote watcher queries"
      record 9 0 0 > "$pending"
      view() {
        printf 'wsrep_cluster_size\t2\nwsrep_cluster_conf_id\t5\nwsrep_cluster_state_uuid\t%s\nwsrep_local_state\t4\nwsrep_cluster_status\tPrimary\n' "$uuid" |
          filter_status "${!#}"
      }
      mariadb() {
        [ "$1 $2" = "-S $SOCK" ] && check_credentials "$@" || return 1
        echo local >> "$TEST_DIR/calls"
        view "$@"
      }
      timeout() {
        [ "$1 $2" = "3 mariadb" ] && check_credentials "$@" || return 1
        echo peer >> "$TEST_DIR/calls"
        view "$@"
      }
      When call _advance_bootstrap_pending_in_watcher 4 Primary
      The status should be success
      The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\nlocal')"
      The path "$pending" should not be exist
      The variable MYSQL_PWD should be undefined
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
      local conf=5 current=$size view_uuid=$uuid omit="" local_state=4 local_status=Primary
      case "$scenario" in
        zero-uuid) view_uuid=$zero ;;
        missing-local-conf) omit=wsrep_cluster_conf_id ;;
        missing-local-uuid) omit=wsrep_cluster_state_uuid ;;
        unset-view) conf=18446744073709551615 ;;
        invalid-view) conf=0 ;;
        sql-error) return 1 ;;
      esac
      if [[ ${!#} = *wsrep_local_state* ]]; then
        case "$scenario" in
          changed-view) conf=6 ;;
          shrunk|grew) current=2 ;;
          grew-new-view) current=2; conf=6 ;;
          grew-donor) current=2; conf=6; local_state=2 ;;
          grew-non-primary) current=2; local_status=non-Primary ;;
          grew-to-three) current=3 ;;
          grew-to-three-new-view) current=3; conf=6 ;;
        esac
      fi
      printf 'wsrep_cluster_size\t%s\nwsrep_cluster_conf_id\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_local_state\t%s\nwsrep_cluster_status\t%s\n' \
        "$current" "$conf" "$view_uuid" "$local_state" "$local_status" | filter_status "${!#}" "$omit"
    }
    timeout() {
      if [ "$1" != 3 ] || [ "$2" != mariadb ]; then fake_timeout "$@"; return; fi
      echo peer >> "$TEST_DIR/calls"
      local remote_state=4 remote_status=Primary remote_uuid=$uuid conf=5 omit=""
      case "$scenario" in
        joining) remote_state=2 ;;
        pod-2-joining) if [ "$4" = pod-2 ]; then remote_state=2; fi ;;
        partition) remote_status=non-Primary ;;
        different) remote_uuid=$other ;;
        alternate) conf=6 ;;
        stalled) return 124 ;;
        missing-peer-conf) omit=wsrep_cluster_conf_id ;;
        missing-peer-uuid) omit=wsrep_cluster_state_uuid ;;
      esac
      printf 'wsrep_cluster_conf_id\t%s\nwsrep_cluster_state_uuid\t%s\nwsrep_local_state\t%s\nwsrep_cluster_status\t%s\n' \
        "$conf" "$remote_uuid" "$remote_state" "$remote_status" | filter_status "${!#}" "$omit"
    }
    tick() {
      _advance_bootstrap_pending_in_watcher "$state" "$status" || return 1
    }

    Context "single replica"
      single_setup() {
        COMPONENT_REPLICAS=1
        POD_NAME=pod-0
        PEER_FQDNS=pod-0.headless.ns.svc.cluster.local
        size=1
        scenario=regular
      }
      BeforeEach single_setup

      It "initializes and completes two consecutive clean restarts without remote SQL"
        rm "$pending"
        lifecycle() {
          restart && [ "$(cat "$pending")" = "$(initial 0)" ] || return 1
          tick && [ ! -e "$pending" ] || return 1
          local seqno
          for seqno in 9 10; do
            touch "$shutdown"
            write_grastate "$seqno" 1
            restart && [ "$GALERA_BOOTSTRAP_CATEGORY" = direct ] || return 1
            [ "$(cat "$pending")" = "$(record "$seqno" 0 0)" ] || return 1
            tick && [ ! -e "$pending" ] || return 1
          done
        }
        When call lifecycle
        The status should be success
        The output should include "will bootstrap"
        The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\n%.0s' {1..9})"
      End

      It "cleans a legacy empty record after confirming the single-member view"
        : > "$pending"
        When call tick
        The status should be success
        The path "$pending" should not be exist
        The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\nlocal')"
      End

      Context "restart before full convergence"
        Parameters:matrix
          early-stop initial-no-stop markerless scaled-down
          matched mismatch failed timeout
        End
        It "checks local recovery for $1 with $2 position"
          write_grastate 9 1
          case "$1" in
            early-stop) initial 0 > "$pending"; touch "$shutdown" ;;
            initial-no-stop) initial 0 > "$pending" ;;
            markerless) rm "$pending" ;;
            scaled-down) record 8 0 1 > "$pending"; touch "$shutdown" ;;
          esac
          case "$2" in
            mismatch) recovery="Recovered position: $uuid:8" ;;
            failed) recover_rc=1 ;;
            timeout) recover_rc=137 ;;
          esac
          When call restart
          if [ "$1" = markerless ]; then
            The variable GALERA_BOOTSTRAP_CATEGORY should equal none
          else
            The variable GALERA_BOOTSTRAP_CATEGORY should equal verify
          fi
          if [ "$2" = matched ]; then
            The status should be success
            The output should include "will bootstrap"
            The contents of file "$pending" should include revoked=0
          else
            The status should eq 1
            The output should include "Galera bootstrap refused:"
            The variable GALERA_BOOTSTRAP_DEFER_REASON should include "local recovered position"
          fi
          The contents of file "$TEST_DIR/calls" should equal recovery
        End
      End

      Context "unsafe restart"
        Parameters:value crash revoked
        It "refuses $1 even without remote peers"
          case "$1" in
            crash) write_grastate -1 1; touch "$shutdown" ;;
            revoked) write_grastate 9 1; record 9 1 1 > "$pending" ;;
          esac
          When call restart
          The status should eq 1
          The output should include "Galera bootstrap refused:"
          The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
          The path "$TEST_DIR/calls" should not be exist
        End
      End

      Context "incomplete local view"
        Parameters:value donor refresh-failed zero-uuid invalid-view unset-view changed-view growing grew-non-primary
        It "keeps the pending record on $1"
          scenario=$1
          case "$scenario" in
            donor) state=2 ;;
            refresh-failed) state="" ;;
            growing) size=2 ;;
          esac
          When call tick
          The status should be success
          if [ "$scenario" = growing ]; then
            The contents of file "$pending" should equal "$(record 9 0 1)"
          else
            The contents of file "$pending" should equal "$(record 9 0 0)"
          fi
          The contents of file "$TEST_DIR/calls" should not include peer
        End
      End

      Context "scale-out during the final local check"
        Parameters:value grew grew-new-view grew-donor
        It "revokes immediately on $1 and refuses the next clean restart without preStop"
          scenario=$1
          check_restart() {
            tick || return 2
            after_tick=$(cat "$pending") || return 2
            write_grastate 10 1
            recovery="WSREP: Recovered position: $uuid:10"
            restart
          }
          When call check_restart
          The variable after_tick should equal "$(record 9 0 1)"
          The status should eq 1
          The output should include "Galera bootstrap refused:"
          The variable GALERA_BOOTSTRAP_CATEGORY should equal revoked
          The variable GALERA_BOOTSTRAP_DEFER_REASON should not be blank
          The contents of file "$pending" should equal "$(record 9 0 1)"
          The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\nlocal')"
        End
      End

      It "reports a failed revocation barrier during the final local check"
        scenario=grew
        _fsync_path() { [ "$1" != "$pending" ]; }
        When call tick
        The status should eq 1
        The stderr should include "could not suspend bootstrap authority"
        The contents of file "$pending" should equal ""
      End
    End

    Context "two-replica watcher membership"
      Parameters:value stale duplicate no-name grew-to-three grew-to-three-new-view pod-2-joining all-synced
      It "checks coverage of the actual view on $1"
        scenario=$1
        COMPONENT_REPLICAS=2
        POD_NAME=pod-0
        PEER_FQDNS=pod-0,pod-1
        case "$scenario" in
          duplicate) PEER_FQDNS=pod-0,pod-1,POD-1.headless.svc ;;
          no-name) POD_NAME=""; size=2 ;;
          grew-to-three*) size=2 ;;
          pod-2-joining|all-synced) PEER_FQDNS=pod-0,pod-1,pod-2 ;;
        esac
        When call tick
        The status should be success
        if [ "$scenario" = all-synced ]; then
          The path "$pending" should not be exist
        else
          The contents of file "$pending" should equal "$(record 9 0 1)"
        fi
        case "$scenario" in
          stale|duplicate|no-name)
            The contents of file "$TEST_DIR/calls" should not include peer ;;
          grew-to-three*)
            The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\nlocal')" ;;
          pod-2-joining)
            The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\npeer')" ;;
          all-synced)
            The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\npeer\nlocal')" ;;
        esac
      End
    End

    Context "no evidence of a join"
      Parameters:value absent secondary single contradictory-membership sql-error
      It "does not revoke on $1"
        scenario=$1
        case "$1" in
          absent) rm "$pending" ;;
          secondary) status=non-Primary ;;
          single) size=1 ;;
          contradictory-membership) size=1; COMPONENT_REPLICAS=1 ;;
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
      Parameters:value donor partial initial joining partition different alternate changed-view shrunk stalled incomplete unset-view zero-uuid missing-local-conf missing-local-uuid missing-peer-conf missing-peer-uuid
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
          donor|partial|initial|incomplete|unset-view|zero-uuid|missing-local-*)
            The contents of file "$TEST_DIR/calls" should not include peer
            ;;
          stalled|missing-peer-*)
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

    It "leaves the marker absent and stops querying after unlink even if directory sync keeps failing"
      scenario=regular
      record 9 0 1 > "$pending"
      _fsync_path() {
        if [ "$1" = "$DATA_DIR" ]; then
          echo sync >> "$TEST_DIR/calls"
          return 1
        fi
      }
      two_ticks() {
        tick && return 1
        [ "$?" = 1 ] && [ ! -e "$pending" ] || return 1
        tick
      }
      When call two_ticks
      The status should be success
      The stderr should include "could not durably remove $pending"
      The path "$pending" should not be exist
      The contents of file "$TEST_DIR/calls" should equal "$(printf 'local\nlocal\npeer\npeer\nlocal\nsync')"
    End

    It "keeps the fence on cleanup failure for the next tick"
      scenario=regular
      rm() { return 1; }
      When call tick
      The status should be failure
      The stderr should include "could not durably remove $pending"
      The contents of file "$pending" should include revoked=1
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
End
