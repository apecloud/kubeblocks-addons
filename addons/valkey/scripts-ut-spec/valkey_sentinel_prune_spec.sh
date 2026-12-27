# shellcheck shell=bash
# ShellSpec calls hooks and mocks by name and reads the script's variables.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "valkey_sentinel_prune_spec.sh requires Bash 4 or higher."
  exit 0
fi

# shellcheck source=/dev/null
source ./utils.sh
common_library_file="$SHELLSPEC_TMPBASE/prune-common.sh"
generate_common_library "$common_library_file"

Describe "Valkey Sentinel pruning on startup and steady-state patrol"
  Include "$common_library_file"
  Include ../scripts/valkey-sentinel-prune.sh

  setup_cluster() {
    ut_mode=true
    HOSTNAME=valkey-3
    VALKEY_COMPONENT_NAME=vk
    SENTINEL_COMPONENT_NAME=sentinel
    SENTINEL_POD_FQDN_LIST=s0,s1,s2
    SERVICE_PORT=6379
    SENTINEL_SERVICE_PORT=26379
    VALKEY_DEFAULT_PASSWORD=data-secret
    SENTINEL_PASSWORD=sentinel-secret
    scenario="alias"
    domain=vk-headless.ns.svc.custom.domain
    primary=primary
    work="$SHELLSPEC_TMPBASE/prune"
    mkdir -p "$work"
    PRUNE_RESOLV_CONF="$work/resolv.conf"
    dns_pids=()
    calls="$work/calls"
    : > "$calls"
    elapsed=0
  }
  Before "setup_cluster"

  cleanup_cluster() {
    local pid
    for pid in "${dns_pids[@]}"; do
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    done
    rm -rf "$work"
  }
  After "cleanup_cluster"

  Describe "monotonic clock"
    read_uptime() { uptime=$stamp; }

    Context "fractional uptime"
      Parameters
        1000.08 100008
        1000.09 100009
      End
      It "parses $1 in decimal centiseconds"
        stamp=$1
        When call now
        The status should be success
        The value "$clock" should eq "$2"
      End
    End

    It "rejects malformed uptime"
      stamp=1000.xx
      When call now
      The status should be failure
    End
  End

  Describe "CLI arguments"
    # Exercise exec for the lease and check what an external CLI inherits.
    install_cli() {
      export PATH="$work:$PATH" VALKEYCLI_AUTH=stale REDISCLI_AUTH=stale
      cat > "$work/valkey-cli" <<'CLI'
#!/bin/bash
printf '%s\n' "$*"
[[ ${VALKEYCLI_AUTH-unset} == "$expected_auth" && ${REDISCLI_AUTH-unset} == "$expected_auth" ]]
CLI
      cat > "$work/timeout" <<'TIMER'
#!/bin/bash
[[ $1 == --foreground && -n $2 ]] || exit 1
shift 2
exec "$@"
TIMER
      chmod +x "$work/valkey-cli" "$work/timeout"
    }
    Before "install_cli"

    It "bounds data queries and passes the data password only in the environment"
      VALKEY_CLI_TLS_ARGS="--tls --cacert /tls/ca.crt"
      export expected_auth=$VALKEY_DEFAULT_PASSWORD
      When run prune_cli data 127.0.0.1 6380 INFO replication
      The status should be success
      The output should eq "--no-auth-warning --raw -h 127.0.0.1 -p 6380 --tls --cacert /tls/ca.crt INFO replication"
    End

    It "passes the separate Sentinel password only in the environment"
      VALKEY_CLI_TLS_ARGS="--tls"
      export expected_auth=$SENTINEL_PASSWORD
      When run prune_cli sentinel s0 26380 SENTINEL MYID
      The status should be success
      The output should eq "--no-auth-warning --raw -h s0 -p 26380 --tls SENTINEL MYID"
    End

    It "passes the data password to the lease only in the environment"
      unset VALKEY_CLI_TLS_ARGS
      export expected_auth=$VALKEY_DEFAULT_PASSWORD
      When run prune_cli lease primary 6379
      The status should be success
      The output should eq "--no-auth-warning --raw -h primary -p 6379"
    End

    Context "without credentials"
      Parameters:value data sentinel lease
      It "unsets inherited CLI authentication for $1"
        unset VALKEY_DEFAULT_PASSWORD SENTINEL_PASSWORD VALKEY_CLI_TLS_ARGS
        export expected_auth=unset
        When run prune_cli "$1" host 6379
        The status should be success
        The output should eq "--no-auth-warning --raw -h host -p 6379"
      End
    End

    Context "remaining budget"
      install_timer() {
        cat > "$work/timeout" <<'TIMER'
#!/bin/bash
echo "$1 $2 $3"
TIMER
        chmod +x "$work/timeout"
      }
      Before "install_timer"

      Context "positive budget"
        Parameters
          1 0.01
          109 1.09
          299 2.99
          300 3
          301 3
        End
        It "limits the CLI to $2 seconds for $1 centiseconds remaining"
          clock=1000
          deadline=$((clock + $1))
          When run prune_cli data valkey-3 6379 INFO server
          The status should be success
          The output should eq "--foreground $2 valkey-cli"
        End
      End

      It "does not invoke timeout with an exhausted budget"
        clock=1000
        deadline=$clock
        When run prune_cli data valkey-3 6379 INFO server
        The status should be failure
        The output should eq ""
      End
    End
  End

  Describe "probe_dns_nxdomain()"
    # Each server has its own loopback UDP port and scripted reply policy.
    start_dns() {
      local mode=$1 port_file="$work/port-$1" i
      perl - "$mode" "$calls" > "$port_file" <<'DNS' &
use strict;
use IO::Socket::IP;
my ($mode, $calls) = @ARGV;
my $sock = IO::Socket::IP->new(LocalHost => "127.0.0.1", LocalPort => 0, Proto => "udp") or die $!;
alarm 20;
$| = 1;
print $sock->sockport, "\n";
while (defined $sock->recv(my $query, 512)) {
    my ($id, $flags, $qd) = unpack("n3", $query);
    my ($type, $class) = unpack("n2", substr($query, -4));
    my $name = substr($query, 12, -4);
    my $host = $name eq "\3pri\2vk\2ns\0" ? "pri" : $name eq "\3old\2vk\2ns\0" ? "old" : "invalid";
    next unless $flags == 0x0100 && $qd == 1 && $class == 1 && $host ne "invalid";
    open my $trace, ">>", $calls or die $!;
    print $trace "$mode $host $type\n";
    close $trace;
    my $question = substr($query, 12);
    my ($status, $answers) = (0x8180, 1);
    if ($mode eq "public") {
        ($status, $answers) = (0x8183, 0);
    } elsif ($host eq "pri") {
        $answers = 0 if $mode =~ /^ipv6/ && $type == 1;
    } else {
        next if $mode eq "timeout";
        ($status, $answers) = (0x8183, 0);
        ($status, $answers) = (0x8180, 1) if $mode eq "present";
        $status = 0x8180 if $mode eq "ipv6_nodata" || $mode eq "nodata";
        $status = 0x8182 if $mode eq "servfail";
        $status = 0x8185 if $mode eq "refused";
        $status |= 0x0200 if $mode eq "truncated";
        $status |= 0x0800 if $mode eq "opcode";
        $status &= 0x7fff if $mode eq "not_reply";
        $answers = 1 if $mode eq "nx_with_answer";
        $qd = 0 if $mode eq "no_question";
        $id ^= 1 if $mode eq "bad_id";
        $question =~ s/old/bad/ if $mode eq "bad_question";
        $question = uc $question if $mode eq "uppercase";
    }
    my $response = pack("n6", $id, $status, $qd, $answers, 0, 0) . $question;
    my $address = $type == 1 ? "\x7f\0\0\1" : ("\0" x 15) . "\1";
    $response .= pack("nnnNn", 0xc00c, $type, 1, 30, length $address) . $address if $answers;
    $sock->send($mode eq "short" && $host eq "old" ? "short" : $response);
}
DNS
      dns_pids+=("$!")
      for ((i=0; i<200; i++)); do
        [[ -s $port_file ]] && break
        sleep 0.01
      done
      [[ -s $port_file ]] || return 1
      local address=127.0.0.1
      if [[ -s $PRUNE_RESOLV_CONF ]]; then address="[127.0.0.1]"; fi
      echo "nameserver $address:$(<"$port_file")" >> "$PRUNE_RESOLV_CONF"
    }

    probe() {
      local server
      for server in "$@"; do start_dns "$server" || return 2; done
      probe_dns_nxdomain pri.vk.ns old.vk.ns
    }

    Context "verified responses"
      Parameters
        nxdomain 0 'pri 1,old 1'
        uppercase 0 'pri 1,old 1'
        ipv6 0 'pri 1,pri 28,old 28'
        ipv6_nodata 1 'pri 1,pri 28,old 28'
        present 1 'pri 1,old 1'
        nodata 1 'pri 1,old 1'
        public 1 'pri 1'
        timeout 1 'pri 1,old 1,old 1,old 1'
      End
      It "checks the canary and uses the same address family ($1)"
        When call probe "$1"
        The status should eq "$2"
        The value "$(cut -d' ' -f2- "$calls" | paste -sd, -)" should eq "$3"
      End
    End

    Context "inconclusive replies"
      Parameters:value servfail refused truncated bad_id bad_question short opcode not_reply no_question nx_with_answer
      It "does not accept $1 as evidence of deletion"
        When call probe "$1"
        The status should eq 1
        The contents of file "$calls" should include "$1 old 1"
      End
    End

    It "skips public DNS returning NXDOMAIN for the primary and tries another server after SERVFAIL"
      When call probe public servfail nxdomain
      The status should be success
      The contents of file "$calls" should not include "public old"
      The contents of file "$calls" should include "nxdomain old 1"
    End

    It "does not consult a fourth nameserver"
      When call probe public refused servfail nxdomain
      The status should eq 1
      The contents of file "$calls" should not include "nxdomain"
    End

    Context "existing pods"
      Parameters:value present nodata ipv6_nodata
      It "stops at NOERROR even when a later server would answer NXDOMAIN ($1)"
        When call probe "$1" nxdomain
        The status should eq 1
        The contents of file "$calls" should not include "nxdomain"
      End
    End

    It "fails closed without a readable resolver configuration"
      When call probe_dns_nxdomain pri.vk.ns old.vk.ns
      The status should eq 1
    End

    It "fails closed without Perl"
      without_perl() {
        local PATH=$work
        probe_dns_nxdomain pri.vk.ns old.vk.ns
      }
      echo "nameserver 127.0.0.1" > "$PRUNE_RESOLV_CONF"
      When call without_perl
      The status should eq 1
    End

    It "bounds DNS by the remaining observation budget and rejects late results"
      read_uptime() { uptime=$stamp; }
      timeout() { echo "$1 $2 $3"; stamp=10.13; }
      stamp=10.00
      deadline=1012
      echo "nameserver 127.0.0.1" > "$PRUNE_RESOLV_CONF"
      When call probe_dns_nxdomain pri.vk.ns old.vk.ns
      The status should eq 1
      The output should eq "--foreground 0.12 perl"
    End
  End

  Describe "prune_daemon()"
    daemon_run() {
      local daemon_pid=$BASHPID
      prune_daemon
    }

    stop_daemon() {
      echo "$BASHPID" > "$work/child"
      kill -TERM "$daemon_pid"
      exec sleep 5
    }

    timeout() {
      local round=0
      local -a codes=(20 0 124 20 1 20 10 20)
      if [[ -s $work/round ]]; then read -r round < "$work/round"; fi
      echo "$_VALKEY_PRUNE_PASS_MODE $1" >> "$calls"
      if [[ $scenario == stop_pass ]]; then stop_daemon; fi
      echo "$((round + 1))" > "$work/round"
      return "${codes[round]}"
    }

    sleep() {
      echo "$1" >> "$calls"
      if [[ $(<"$work/round") == 8 ]]; then stop_daemon; fi
    }

    It "runs startup once, preserves backoff across NOOP and clears it after a successful cooldown"
      When run daemon_run
      The status should eq 0
      The stdout should include "124"
      The stdout should include "900"
      The contents of file "$calls" should eq "$(printf '%s\n' 'startup 300' 120 'patrol 300' 60 'patrol 300' 240 'patrol 300' 480 'patrol 300' 900 'patrol 300' 900 'patrol 300' 120 'patrol 300' 120)"
      The value "$(kill -0 "$(<"$work/child")" 2>/dev/null && echo alive || echo gone)" should eq gone
    End

    It "terminates and reaps an active pass on TERM"
      scenario=stop_pass
      When run daemon_run
      The status should eq 0
      The contents of file "$calls" should eq "startup 300"
      The value "$(kill -0 "$(<"$work/child")" 2>/dev/null && echo alive || echo gone)" should eq gone
    End
  End

  Describe "background prune daemon"
    gnu_timeout=""
    for timer in timeout gtimeout; do
      if "$timer" --foreground 1 true >/dev/null 2>&1; then
        gnu_timeout=$(command -v "$timer")
        break
      fi
    done
    Skip if "GNU timeout is unavailable" [ -z "$gnu_timeout" ]

    # Keep the production hook, pass, lease and both GNU timeouts. Only
    # substitute the mounted paths, discovery result and CLI responses.
    prepare_daemon() {
      export work PATH="$work:$PATH" HOSTNAME VALKEY_COMPONENT_NAME SENTINEL_COMPONENT_NAME SENTINEL_POD_FQDN_LIST
      if [[ ${gnu_timeout##*/} == gtimeout ]]; then ln -s "$gnu_timeout" "$work/timeout"; fi
      sed -e "1s|/bin/bash|$BASH|" -e "s|/scripts/|$work/|g" -e "s|/proc/uptime|$work/uptime|g" \
        ../scripts/valkey-sentinel-prune.sh > "$work/valkey-sentinel-prune.sh"
      sed "s|/scripts/|$work/|g" ../scripts/valkey-start.sh > "$work/start.sh"
      echo '1000.00 0.00' > "$work/uptime"
      cat > "$work/common.sh" <<'COMMON'
sleep_when_ut_mode_false() { :; }
observe() {
  if [[ $phase == query ]]; then
    primary_host=primary primary_port=6379
    candidates[s0/old]=dead
  fi
}
COMMON
      cat > "$work/valkey-cli" <<'CLI'
#!/bin/bash
case "$*" in
  *" INFO replication") echo role:master; exit 0 ;;
  *" CLIENT LIST TYPE normal") echo "$PPID $$" > "$work/query" ;;
  *)
    read -r command
    [[ $command == "CLIENT SETNAME valkey-sentinel-prune-$HOSTNAME" ]] || exit 1
    echo "$PPID $$" > "$work/lease" ;;
esac
exec sleep 30
CLI
      chmod +x "$work/valkey-sentinel-prune.sh" "$work/valkey-cli"
    }
    Before "prepare_daemon"

    interrupt_daemon() (
      local signal=$1 daemon i child pass lease timer query_pid pid guard=""
      local -a children=()
      export phase=$2
      # shellcheck source=/dev/null
      __SOURCED__=1 source "$work/start.sh"
      start_sentinel_prune_daemon > "$work/log" 2>&1
      daemon=$!
      trap 'kill -TERM "$daemon" "${children[@]}" "$guard" 2>/dev/null || true; wait' EXIT
      for ((i=0; i<200; i++)); do
        if [[ $phase == sleep ]]; then
          if child=$(pgrep -P "$daemon" -x sleep); then children=("$child"); break; fi
        elif [[ -s $work/lease && -s $work/query ]]; then
          read -r pass lease < "$work/lease"
          read -r timer query_pid < "$work/query"
          child=$(pgrep -P "$daemon") || return 1
          children=("$child" "$pass" "$lease" "$timer" "$query_pid")
          # No intermediate Bash may exit before reaping its child.
          [[ $(pgrep -P "$child") == "$pass" ]] || { echo "extra pass shell"; return 1; }
          [[ $(pgrep -P "$pass" -x 'g?timeout') == "$timer" ]] || { echo "extra query shell"; return 1; }
          break
        fi
        sleep 0.01
      done
      (( ${#children[@]} )) || { cat "$work/log"; return 1; }
      for pid in "${children[@]}"; do kill -0 "$pid" || return 1; done
      # Bound the wait without polling past a short orphan window.
      trap ':' ALRM
      perl -e 'sleep 2; kill "ALRM", shift' "$BASHPID" &
      guard=$!
      kill "-$signal" "$daemon" || return 1
      wait "$daemon" || return 1
      for pid in "${children[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then echo "unreaped process $pid"; return 1; fi
      done
      trap - EXIT
      kill -TERM "$guard"
      wait "$guard" 2>/dev/null || true
    )

    Parameters
      TERM sleep
      TERM query
    End
    It "exits cleanly on $1 during $2 and reaps all children"
      When run interrupt_daemon "$1" "$2"
      The status should eq 0
      The output should eq ""
    End
  End

  Describe "prune_main()"
    # A jump advances the clock when send_query timestamps the reply.
    # A gap advances it on the next read, after the reply was timestamped.
    read_uptime() {
      if [[ -s "$work/jump" ]]; then
        read -r elapsed < "$work/jump"
        : > "$work/jump"
      fi
      if [[ -s "$work/gap" ]]; then
        local gap
        read -r gap < "$work/gap"
        echo "$((elapsed + gap))" > "$work/jump"
        : > "$work/gap"
      fi
      printf -v uptime '%d.%02d' "$((1000 + elapsed / 100))" "$((elapsed % 100))"
      echo "$elapsed" > "$work/elapsed"
    }

    sleep_when_ut_mode_false() {
      echo "$elapsed sleep $1" >> "$calls"
      elapsed=$((elapsed + $1 * 100))
      # Synchronize with the background reader without a real two-second wait.
      if [[ $1 == 2 && ! -f $work/named ]]; then
        local i
        for ((i=0; i<100; i++)); do
          [[ -f $work/named ]] && break
          sleep 0.01
        done
      fi
    }

    # All command substitutions share the same on-disk call trace and state.
    next_count() {
      local file="$work/$1"
      count=0
      if [[ -s $file ]]; then read -r count < "$file"; fi
      count=$((count + 1))
      echo "$count" > "$file"
    }

    clients() {
      local count own=10
      next_count lists
      echo "id=1 addr=local name=app db=0"
      echo "id=100 addr=other name=valkey-sentinel-prune-other db=0"
      case "$scenario" in
        busy) echo "id=9 name=valkey-sentinel-prune-first" ;;
        takeover) if ((count == 1)); then echo "id=9 name=valkey-sentinel-prune-first"; fi ;;
        duplicate) echo "id=9 name=valkey-sentinel-prune-valkey-3" ;;
        lost) if ((count > 1)); then return 0; fi ;;
        smaller) if ((count > 1)); then echo "id=9 name=valkey-sentinel-prune-first"; fi ;;
        dead_lost) if [[ -f $work/observed ]]; then return 0; fi ;;
        dead_smaller) if [[ -f $work/observed ]]; then echo "id=9 name=valkey-sentinel-prune-first"; fi ;;
        second_connection) if ((count > 1)); then echo "id=11 name=valkey-sentinel-prune-valkey-3"; fi ;;
        replaced) if ((count > 1)); then own=11; fi ;;
        lost_after_first|delay_lost) if ((count > 2)); then return 0; fi ;;
      esac
      echo "id=$own addr=local name=valkey-sentinel-prune-valkey-3 db=0"
    }

    primary_info() {
      local role=master id=aa state=online count
      # Count the first of INFO and MASTER once per lease recheck, in either order.
      if [[ $lists -gt 1 && ! -f $work/reset-s0 && ! -f $work/primary-$lists ]]; then
        : > "$work/primary-$lists"
        if [[ ! -f $work/guarded-$lists ]]; then next_count samples; fi
      fi
      if [[ $no_live == true || ( $scenario == dead_final_zero && -f $work/samples ) ]]; then
        printf 'run_id:aa\r\nrole:master\r\nconnected_slaves:0\r\n'
        return
      fi
      case "$scenario" in
        dead_final_zero)
          printf 'run_id:aa\r\nrole:master\r\nconnected_slaves:1\r\n'
          printf 'slave0:ip=%s,port=%s,state=online\r\n' "$ip3" "$port3"
          return ;;
        wrong_role) role=slave ;;
        wrong_id) id=bb ;;
        offline) state=wait_bgsave ;;
      esac
      printf '# Server\r\nrun_id:%s\r\n# Replication\r\nrole:%s\r\nconnected_slaves:2\r\n' "$id" "$role"
      printf 'slave0:ip=%s,port=%s,state=%s,offset=1,lag=0\r\n' "$ip3" "$port3" "$state"
      printf 'slave1:ip=%s,port=6379,state=online,offset=2,lag=0\r\n' "$ip4"
    }

    master_reply() {
      local flags=master role=master host=$primary port=6380 epoch=7 runid=aa ping=1999 down=5000 count
      if [[ $scenario == new_epoch ]] && ((round > 1)); then epoch=8; fi
      if [[ $node == s2 ]]; then
        case "$scenario" in
          unreachable) return 1 ;;
          bad_reply) echo "NOAUTH $SENTINEL_PASSWORD"; return ;;
          o_down|s_down|failover_in_progress|force_failover|master_reboot) flags="master,$scenario" ;;
          reported_slave) role=slave ;;
          address) host=elsewhere ;;
          port) port=6381 ;;
          epoch) epoch=8 ;;
          new_epoch) epoch=8 ;;
          master_id) runid=cc ;;
          hidden) n=4 ;;
          count_mismatch) if ((round == 1)); then n=4; fi ;;
          guard_epoch) if ((round > 3)); then epoch=8; fi ;;
          post_epoch) if [[ -f $work/flushed ]]; then epoch=8; fi ;;
          post_address) if [[ -f $work/flushed ]]; then host=elsewhere; fi ;;
        esac
      fi
      # The first MASTER after each lease recheck is the final target sample.
      if [[ $node == s0 && $lists -gt 1 && ! -f $work/reset-s0 ]]; then
        next_count "guarded-$lists"
        if ((count == 1)); then
          if [[ -f $work/primary-$lists ]]; then
            read -r count < "$work/samples"
          else
            next_count samples
          fi
          case "$scenario" in
            ping) ping=2000 ;;
            down) down=4999 ;;
            final_flags) flags=master,s_down ;;
            final_switchover) if [[ -f $work/primary-$lists ]]; then flags=master,failover_in_progress,force_failover; fi ;;
            slow_master) echo "$((elapsed + 280))" > "$work/jump" ;;
            slow_master_once) if ((count == 1)); then echo "$((elapsed + 280))" > "$work/jump"; fi ;;
            delay) echo 200 > "$work/gap" ;;
            delay_once|delay_lost|delay_dead|delay_id) if ((count == 1)); then echo 200 > "$work/gap"; fi ;;
            gap_*) if ((count == 1)); then echo "${scenario#gap_}" > "$work/gap"; fi ;;
          esac
        fi
      fi
      if [[ $scenario == changed_epoch && -f $work/reset-s0 ]]; then epoch=8; fi
      printf '%s\r\n' name vk ip "$host" port "$port" runid "$runid" flags "$flags" \
        role-reported "$role" config-epoch "$epoch" num-slaves "$n" \
        last-ok-ping-reply "$ping" down-after-milliseconds "$down"
    }

    peers() {
      local peer id flags
      for peer in s0 s1 s2; do
        [[ $node == "$peer" ]] && continue
        flags=sentinel
        id="f${peer#s}"
        if [[ $node == s2 && $peer == s1 ]]; then
          case "$scenario" in
            missing_peer) continue ;;
            alien_peer) id=ff ;;
            duplicate_peer) id=f0 ;;
            self_peer) id=f2 ;;
            peer_down) flags=sentinel,s_down ;;
            peer_disconnected) flags=disconnected,sentinel ;;
          esac
        fi
        if [[ $scenario == lost_peer && -f $work/reset-$node ]]; then continue; fi
        printf '%s\r\n' name "advertised-$peer" runid "$id" flags "$flags"
      done
    }

    replica() {
      printf '%s\r\n' name "$1" ip "${1%:*}" port "${1##*:}" runid "$2" flags "${3:-slave}" role-reported "${4:-slave}" \
        master-link-status "${5:-ok}" info-refresh "${6:-100}"
    }

    dead_replica() {
      local host="$1.$domain" flags=$2 down=60000 name
      case "$scenario" in
        dead_short) down=59999 ;;
        dead_minimum) down=29999 ;;
        dead_bad_time) down=unknown ;;
        dead_nodeport) host=10.0.0.1 ;;
        dead_foreign) host="valkey-1.vk-headless.nsXsvc.custom.domain" ;;
        dead_nested) host="old.valkey-1.$domain" ;;
        dead_primary) host="valkey-0.$domain" ;;
        dead_root) host="$host." ;;
        dead_extra) flags=s_down,slave,promoted ;;
        dead_revived) if [[ $node == s0 && -f $work/samples ]]; then flags=slave; fi ;;
        dead_shrunk) if [[ $node == s0 && -f $work/samples ]]; then down=1; fi ;;
        dead_changed) if ((round == 3)); then host="valkey-6.$domain"; fi ;;
      esac
      name="$host:6379"
      if [[ $scenario == dead_bad_name ]]; then name=elsewhere:6379; fi
      printf '%s\r\n' name "$name" ip "$host" port 6379 runid "" flags "$flags" s-down-time "$down" info-refresh 90000
    }

    probe_dns_nxdomain() {
      echo "$1 $2" >> "$work/dns"
      [[ $1 == "valkey-0.$domain" && $2 == "valkey-"*".$domain" ]] || return 1
      case "$scenario" in
        dead_exists) return 1 ;;
        dead_slow) elapsed=$((elapsed + 200)) ;;
        dead_budget)
          if [[ -f $work/lists ]]; then elapsed=$((elapsed + 2200)); else elapsed=300; fi ;;
        dead_recheck) if [[ -f $work/lists ]]; then return 1; fi ;;
      esac
    }

    replicas() {
      local name3="$ip3:$port3" alias=valkey-1:6379 id=33 flags=slave role=slave link=ok age=100 id4=44
      local flags3=slave count
      [[ $ip3 == *:* ]] && name3="[$ip3]:$port3"
      if [[ -f $work/reset-$node ]]; then
        if [[ $no_live == true ]]; then return 0; fi
        if [[ $scenario == timeout ]]; then return 0; fi
        if [[ $scenario == boundary && $elapsed -lt 28400 ]]; then return 0; fi
        if [[ $scenario == still_wrong ]]; then id4=33; fi
        replica "$name3" 33
        replica "$ip4:6379" "$id4"
        return
      fi
      case "$scenario" in
        dead_*)
          if [[ $scenario != dead_mixed ]]; then dead_replica valkey-1 s_down,slave; fi
          case "$scenario" in
            dead_many|dead_only|dead_mixed) dead_replica valkey-2 s_down,slave,disconnected ;;
            dead_lost|dead_smaller)
              # Change ownership during the first reset_target observation.
              if [[ $node == s2 && $round == 4 ]]; then : > "$work/observed"; fi ;;
          esac
          if [[ $no_live == true ]]; then return 0; fi ;;
        late|late_01|late_92|boundary)
          # Finish the global check at 260s, then delay the target REPLICAS reply.
          if [[ $node == s2 && $round == 4 ]]; then
            echo 26000 > "$work/jump"
          elif [[ $node == s0 && $elapsed == 26000 ]]; then
            case "$scenario" in
              late) echo 26100 > "$work/jump" ;;
              late_01) echo 26001 > "$work/jump" ;;
              late_92) echo 26092 > "$work/jump" ;;
            esac
          fi ;;
        slow_master_once)
          if [[ $node == s0 && $lists == 2 && -f $work/samples ]]; then
            echo "$((elapsed + 85))" > "$work/jump"
          fi ;;
        delay_dead) if [[ $node == s2 && -f $work/samples ]]; then flags=slave,s_down; fi ;;
        delay_id) if [[ $node == s2 && -f $work/samples ]]; then id=44; fi ;;
        nodeport) alias=10.0.0.1:30003 ;;
        misbound) id4=33 ;;
        unknown_member) id4=ff ;;
        reconfig) replica "$name3" 33 slave,reconf_inprog; name3="" ;;
        promoted) replica "$name3" 33 promoted,slave; name3="" ;;
        stale) age=11000 ;;
        changing_id) if ((round % 2 == 0)); then id=44; fi ;;
        valk21) if ((round < 3)); then flags=slave,s_down; id=ff; link=err; fi ;;
        joining_disconnected) if ((round == 1)); then flags3=slave,disconnected; fi ;;
        dead) flags=slave,s_down ;;
        disconnected) flags=disconnected,slave ;;
        independent) id=ff ;;
        empty_id) id="" ;;
        wrong_report) role=master ;;
        link_down) link=err ;;
        blocker_later) if ((round > 1)) && [[ $node == s2 ]]; then flags=slave,s_down; fi ;;
        guard_dead) if ((round > 3)) && [[ $node == s2 ]]; then flags=slave,s_down; fi ;;
        final_stale|final_id)
          if [[ $node == s0 && $lists == 2 ]]; then
            next_count checked
            if ((count == 1)); then
              if [[ $scenario == final_stale ]]; then age=11000; else id=44; fi
            fi
          fi ;;
      esac
      if [[ -n $name3 ]]; then replica "$name3" 33 "$flags3"; fi
      if [[ $missing == false ]]; then replica "$ip4:6379" "$id4"; fi
      if [[ $scenario == mixed && $node == s2 ]]; then replica old:6379 ff slave,s_down; fi
      if [[ $alias_present == true ]]; then replica "$alias" "$id" "$flags" "$role" "$link" "$age"; fi
    }

    prune_cli() {
      local mode=$1 node=$2 port=$3 count lists=0 round=0 ip3=valkey-3 port3=6379 ip4=valkey-4
      local n=3 missing=false alias_present=true no_live=false
      shift 3
      if [[ $mode == lease ]]; then
        local command
        IFS= read -r command || return 1
        echo "$elapsed $node $port $command" >> "$calls"
        echo "$BASHPID" > "$work/lease-pid"
        : > "$work/named"
        # Block until the task closes the lease.
        IFS= read -r command
        return
      fi
      echo "$elapsed $node $port $*" >> "$calls"
      if [[ -s $work/lists ]]; then read -r lists < "$work/lists"; fi
      if [[ $node == s0 && $* == "SENTINEL MASTER vk" ]]; then next_count rounds; fi
      if [[ -s $work/rounds ]]; then read -r round < "$work/rounds"; fi
      case "$scenario" in
        nodeport) ip3=10.0.0.3; port3=30003 ;;
        dead_*)
          if [[ $scenario != dead_mixed ]]; then alias_present=false; fi
          case "$scenario" in
            dead_many|dead_mixed) n=4 ;;
            dead_only|dead_sole) no_live=true ;;
            dead_confirm_zero) if ((round >= 2)); then no_live=true; fi ;;
            dead_reset_zero) if ((round >= 4)); then no_live=true; fi ;;
            dead_final_zero)
              missing=true
              # Sentinel retains the last online replica until RESET.
              if [[ -f $work/reset-$node ]]; then no_live=true; fi ;;
          esac
          if [[ $no_live == true ]]; then
            n=1
            if [[ $scenario == dead_only ]]; then n=2; fi
          fi ;;
        ipv6) ip3=2001:db8::3 ;;
        changing_live) if ((round % 2 == 0)); then ip4=valkey-5; fi ;;
        guard_live) if ((round > 3)); then ip4=valkey-5; fi ;;
        missing) missing=true ;;
        discovery) if ((round < 3)); then missing=true; fi ;;
        mixed) if [[ $node == s2 ]]; then n=4; fi ;;
        clean|misbound) alias_present=false ;;
        first_clean) if [[ $node == s0 ]]; then alias_present=false; fi ;;
      esac
      if [[ $missing == true ]]; then n=2; fi
      if [[ -f $work/reset-$node || ( $alias_present == false && $scenario != dead_* ) ]]; then
        n=2
        if [[ $no_live == true ]]; then n=0; fi
      fi
      if [[ $scenario == boundary && -f $work/flushed && $node == s2 ]]; then
        echo "$((elapsed + 100))" > "$work/jump"
      elif [[ ( $scenario == slow_flush || $scenario == boundary ) && -f $work/flushed ]]; then
        echo "$((elapsed + 300))" > "$work/jump"
      fi
      case "$node $port $*" in
        "127.0.0.1 6379 INFO replication")
          case "$scenario" in
            late_patrol) echo 1500 > "$work/jump"; printf 'role:master\r\n' ;;
            unready) printf 'role:slave\r\nmaster_link_status:down\r\n' ;;
            local_primary|dead_*|clean) printf 'role:master\r\n' ;;
            *) printf 'role:slave\r\nmaster_link_status:up\r\n' ;;
          esac ;;
        "$primary 6380 INFO server replication") primary_info ;;
        "$primary 6380 CLIENT LIST TYPE normal") clients ;;
        "valkey-3 6379 INFO server"|"10.0.0.3 30003 INFO server"|"2001:db8::3 6379 INFO server")
          if [[ $scenario == missing_runid ]]; then echo "ERR $VALKEY_DEFAULT_PASSWORD"; return; fi
          printf 'run_id:33\r\n' ;;
        "valkey-4 6379 INFO server"|"valkey-5 6379 INFO server") printf 'run_id:44\r\n' ;;
        s?" 26379 SENTINEL MASTER vk") master_reply ;;
        s?" 26379 SENTINEL MYID")
          if [[ $scenario == duplicate_myid && $node == s1 ]]; then echo f0; else echo "f${node#s}"; fi ;;
        s?" 26379 SENTINEL SENTINELS vk") peers ;;
        s?" 26379 SENTINEL REPLICAS vk") replicas ;;
        s?" 26379 SENTINEL RESET vk")
          case "$scenario" in
            reset_err) echo "ERR $SENTINEL_PASSWORD"; return ;;
            reset_zero) echo 0; return ;;
          esac
          : > "$work/reset-$node"
          echo 1 ;;
        s?" 26379 SENTINEL FLUSHCONFIG")
          if [[ $scenario == flush_err ]]; then echo "ERR $SENTINEL_PASSWORD"; return; fi
          : > "$work/flushed"
          if [[ $scenario == slow_flush || $scenario == boundary ]]; then echo "$((elapsed + 300))" > "$work/jump"; fi
          echo OK ;;
        *) echo "unexpected $*" >> "$calls"; return 1 ;;
      esac
    }

    writes() {
      # Reject any other command, including additional arguments or a glob.
      awk -v primary="$primary" '
        $4 == "INFO" && ($5 == "server" || $5 == "replication") && NF == 5 {next}
        $4 " " $5 " " $6 == "INFO server replication" && NF == 6 {next}
        $4 " " $5 " " $6 " " $7 == "CLIENT LIST TYPE normal" && NF == 7 {next}
        $4 == "SENTINEL" && $5 == "MYID" && NF == 5 {next}
        $4 == "SENTINEL" && $5 ~ /^(MASTER|SENTINELS|REPLICAS)$/ && $6 == "vk" && NF == 6 {next}
        $4 == "SENTINEL" && $5 == "RESET" && $6 == "vk" && NF == 6 {print $2, $5; next}
        $4 == "SENTINEL" && $5 == "FLUSHCONFIG" && NF == 5 {print $2, $5; next}
        $2 == primary && $3 " " $4 " " $5 " " $6 == "6380 CLIENT SETNAME valkey-sentinel-prune-valkey-3" && NF == 6 {print "lease"; next}
        $2 == "sleep" {next}
        {print "unexpected", $0}
      ' "$calls"
    }

    verify_timing() {
      awk '
        $1 >= 30000 {print "past task deadline"}
        $5 == "MASTER" {sampled[$2]=$1}
        $5 == "RESET" && $1-sampled[$2]>100 {print "stale sample", sampled[$2], $1}
        $5 == "RESET" {start=$1; node=$2; checked=0; if (start>26000) print "late reset"}
        $2 == node && $5 == "REPLICAS" {checked=1; if ($1-start>2500) print "late convergence"}
        $5 == "FLUSHCONFIG" {if ($2!=node || !checked) print "unchecked"; node=""}
        start && $1-start > 3500 {print "past reset budget"}
      ' "$calls"
    }

    lease_state() {
      if kill -0 "$(<"$work/lease-pid")" 2>/dev/null; then echo open; else echo closed; fi
    }

    Context "stable views"
      Parameters:value alias nodeport misbound ipv6 local_primary discovery valk21 joining_disconnected count_mismatch new_epoch takeover delay_once slow_master_once gap_100 gap_101 gap_179
      It "resets and persists one Sentinel at a time ($1)"
        scenario=$1
        checks=4
        retries=0
        waits=0
        if [[ $scenario == takeover ]]; then checks=5; retries=1; fi
        case "$scenario" in
          delay_once|slow_master_once|gap_101|gap_179) checks=5 ;;
          discovery|valk21) waits=2 ;;
          joining_disconnected|count_mismatch|new_epoch) waits=1 ;;
          nodeport) primary=10.0.0.2 ;;
        esac
        When run prune_main
        The status should eq 10
        The stdout should include "valkey-sentinel-prune: reset s2 converged"
        The stdout should not include "secret"
        The value "$(writes)" should eq "$(printf '%s\n' lease 's0 RESET' 's0 FLUSHCONFIG' 's1 RESET' 's1 FLUSHCONFIG' 's2 RESET' 's2 FLUSHCONFIG')"
        The value "$(verify_timing)" should eq ""
        The value "$(grep -c 'CLIENT LIST' "$calls")" should eq "$checks"
        The value "$(grep -c 'sleep 11' "$calls")" should eq 1
        The value "$(grep -c 'sleep 3' "$calls" || true)" should eq "$waits"
        The value "$(grep -c 'sleep 10' "$calls" || true)" should eq "$retries"
        The value "$(awk '/CLIENT SETNAME/ {exit} /s0 26379 SENTINEL MASTER/ {n++} END {print n}' "$calls")" should eq "$((waits + 1))"
        The value "$(lease_state)" should eq closed
        The path "$work/dns" should not be exist
      End
    End

    It "starts at the first Sentinel with a candidate"
      scenario=first_clean
      When run prune_main
      The status should eq 10
      The stdout should include "reset s1 converged"
      The value "$(writes)" should eq "$(printf '%s\n' lease 's1 RESET' 's1 FLUSHCONFIG' 's2 RESET' 's2 FLUSHCONFIG')"
    End

    Context "retired headless replicas"
      Parameters
        dead_single 6
        dead_many 12
        dead_mixed 6
        dead_root 6
        dead_slow 6
      End
      It "uses DNS once per host per full observation and waits for exact convergence ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        if [[ $scenario == dead_root ]]; then primary="$primary."; fi
        VALKEY_POD_FQDN_LIST="valkey-0.$domain,valkey-1.$domain,valkey-2.$domain"
        When run prune_pass patrol
        The status should eq 10
        The stdout should include "reset s2 converged"
        The value "$(writes)" should eq "$(printf '%s\n' lease 's0 RESET' 's0 FLUSHCONFIG' 's1 RESET' 's1 FLUSHCONFIG' 's2 RESET' 's2 FLUSHCONFIG')"
        The value "$(verify_timing)" should eq ""
        The value "$(awk 'END {print NR}' "$work/dns")" should eq "$2"
        The value "$(lease_state)" should eq closed
      End
    End

    Context "zero online replicas"
      Parameters:value dead_sole dead_only
      It "skips patrol before DNS or writes ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_pass patrol
        The status should eq 0
        The stdout should eq ""
        The contents of file "$work/rounds" should eq 1
        The value "$(writes)" should eq ""
        The path "$work/dns" should not be exist
      End

      It "retries startup without DNS or writes ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_main
        The status should eq 0
        The stdout should include "skip: no stable view before deadline"
        The contents of file "$work/elapsed" should eq 3000
        The value "$(writes)" should eq ""
        The path "$work/dns" should not be exist
      End
    End

    Context "zero online replicas under lease"
      Parameters
        dead_confirm_zero 2 0 'skip: no stable view under lease'
        dead_reset_zero 4 20 'stop: topology changed before s0'
      End
      It "releases the lease as soon as the live set becomes empty ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_main
        The status should eq "$3"
        The stdout should include "$4"
        The contents of file "$work/rounds" should eq "$2"
        The value "$(writes)" should eq lease
        The value "$(lease_state)" should eq closed
      End
    End

    It "stops when the primary loses its last replica during the final sample"
      scenario=dead_final_zero
      primary="valkey-0.$domain"
      When run prune_main
      The status should eq 20
      The stdout should include "stop: primary live replicas changed before s0"
      The contents of file "$work/samples" should eq 1
      The contents of file "$work/lists" should eq 2
      The value "$(writes)" should eq lease
      The value "$(lease_state)" should eq closed
    End

    It "stops when a forced failover starts during the final primary check"
      scenario=final_switchover
      When run prune_main
      The status should eq 20
      The stdout should include "stop: s0 primary not confirmed"
      The contents of file "$work/samples" should eq 1
      The contents of file "$work/lists" should eq 2
      The value "$(writes)" should eq lease
      The value "$(lease_state)" should eq closed
    End

    Context "unconfirmed deletion"
      Parameters:value dead_short dead_minimum dead_bad_time dead_extra dead_bad_name dead_primary dead_nested dead_foreign dead_nodeport dead_lb
      It "vetoes $1 before DNS or lease acquisition"
        scenario=$1
        primary="valkey-0.$domain"
        case "$scenario" in
          dead_nodeport) primary=10.0.0.2 ;;
          dead_lb) primary=loadbalancer.example.com ;;
          dead_minimum) PRUNE_DEAD_SDOWN_MS=1 ;;
        esac
        When run prune_pass patrol
        The status should eq 0
        The stdout should eq ""
        The value "$(writes)" should eq ""
        The contents of file "$work/rounds" should eq 1
        The path "$work/dns" should not be exist
      End
    End

    It "does not lease when a partitioned pod still resolves"
      scenario=dead_exists
      primary="valkey-0.$domain"
      When run prune_pass patrol
      The status should eq 0
      The stdout should eq ""
      The contents of file "$work/dns" should eq "$primary valkey-1.$domain"
      The value "$(writes)" should eq ""
    End

    It "skips the entire patrol on a replica after only a local role check"
      _VALKEY_PRUNE_PASS_MODE=patrol
      When run prune_main
      The status should eq 0
      The stdout should eq ""
      The contents of file "$calls" should eq "0 127.0.0.1 6379 INFO replication"
      The path "$work/dns" should not be exist
    End

    It "includes local role discovery in the 15 second patrol budget"
      scenario=late_patrol
      When run prune_pass patrol
      The status should eq 0
      The stdout should eq ""
      The contents of file "$calls" should eq "0 127.0.0.1 6379 INFO replication"
      The contents of file "$work/elapsed" should eq 1500
    End

    It "stops silently at the 35 second confirmation deadline relative to discovery"
      scenario=dead_budget
      primary="valkey-0.$domain"
      When run prune_pass patrol
      The status should eq 0
      The stdout should eq ""
      The contents of file "$work/elapsed" should eq 3800
      The contents of file "$work/rounds" should eq 2
      The value "$(writes)" should eq lease
      The value "$(lease_state)" should eq closed
    End

    It "quietly finishes a healthy primary patrol without taking a lease"
      scenario=clean
      When run prune_pass patrol
      The status should eq 0
      The stdout should eq ""
      The contents of file "$work/rounds" should eq 1
      The value "$(writes)" should eq ""
    End

    It "does not start a pass with fewer than three Sentinels"
      SENTINEL_POD_FQDN_LIST=s0,s1
      When run prune_main
      The status should eq 0
      The stdout should include "skip:"
      The contents of file "$calls" should eq ""
    End

    Context "persistently unsafe replica views"
      Parameters
        mixed
        dead
        disconnected
        independent
        unknown_member
        empty_id
        wrong_report
        link_down
        hidden
        dead_short
      End
      It "retries for up to 30 seconds without acquiring a lease ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_main
        The status should be success
        The stdout should include "valkey-sentinel-prune: skip:"
        The stdout should not include "secret"
        The value "$(writes)" should eq ""
        The value "$(awk '$5 == "REPLICAS" {last=$1} END {print last}' "$calls")" should eq 2700
        The value "$(awk '$1 > 3000' "$work/elapsed")" should eq ""
      End
    End

    Context "short lease confirmation"
      Parameters
        busy 0
        duplicate 0
        blocker_later 0
        dead_recheck 0
        dead_changed 1
        stale 1
        changing_id 1
        changing_live 1
      End
      It "releases the lease after a single confirmation attempt ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_main
        The status should eq 0
        The stdout should include "skip:"
        The value "$(writes)" should eq lease
        The value "$(grep -c 'sleep 11' "$calls" || true)" should eq "$2"
        The value "$(awk '$1 > 3500' "$work/elapsed")" should eq ""
        The value "$(lease_state)" should eq closed
      End
    End

    Context "ineligible or unstable views"
      Parameters
        clean
        unready
        unreachable
        bad_reply
        o_down
        s_down
        failover_in_progress
        force_failover
        master_reboot
        reported_slave
        address
        port
        epoch
        master_id
        missing_peer
        alien_peer
        duplicate_peer
        self_peer
        duplicate_myid
        peer_down
        peer_disconnected
        missing
        reconfig
        promoted
        wrong_role
        wrong_id
        offline
        missing_runid
      End
      It "skips the entire task ($1)"
        scenario=$1
        When run prune_main
        The status should be success
        The stdout should include "valkey-sentinel-prune: skip:"
        The stdout should not include "secret"
        The contents of file "$calls" should not include "RESET"
        The contents of file "$calls" should not include "FLUSHCONFIG"
        The contents of file "$calls" should not include "unexpected"
        The value "$(writes)" should eq ""
        The value "$(awk '$1 > 6000' "$work/elapsed")" should eq ""
      End
    End

    Context "rechecks before RESET"
      Parameters:value lost smaller second_connection replaced guard_dead guard_live guard_epoch final_id final_stale ping down final_flags late late_01 late_92 dead_revived dead_shrunk
      It "stops before issuing any RESET ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        checks=2
        if [[ $scenario == guard_* ]]; then checks=1; fi
        When run prune_main
        The status should eq 20
        The stdout should include "valkey-sentinel-prune: stop:"
        The stdout should not include "secret"
        The value "$(writes)" should eq lease
        The value "$(grep -c 'CLIENT LIST' "$calls")" should eq "$checks"
      End
    End

    Context "lease changes during the full observation"
      Parameters:value dead_lost dead_smaller
      It "stops before the final sample and RESET ($1)"
        scenario=$1
        primary="valkey-0.$domain"
        When run prune_main
        The status should eq 20
        The stdout should include "stop: lease lost"
        The path "$work/observed" should be exist
        The contents of file "$work/rounds" should eq 4
        The contents of file "$work/lists" should eq 2
        The value "$(writes)" should eq lease
        The value "$(lease_state)" should eq closed
      End
    End

    Context "changes during a slow sample"
      Parameters
        delay_lost 'lease lost' 3
        delay_dead 'topology changed' 2
        delay_id 'topology changed' 2
      End
      It "rechecks the lease and all views before sampling again ($1)"
        scenario=$1
        When run prune_main
        The status should eq 20
        The stdout should include "stop: $2"
        The value "$(writes)" should eq lease
        The contents of file "$work/lists" should eq "$3"
        The value "$(grep -c 's2 26379 SENTINEL REPLICAS' "$calls")" should eq 5
        The contents of file "$work/samples" should eq 1
      End
    End

    Context "three consecutive late samples"
      Parameters:value delay slow_master
      It "abandons the target without RESET ($1)"
        scenario=$1
        When run prune_main
        The status should eq 20
        The stdout should include "stop: s0 primary sample too old after three attempts"
        The value "$(writes)" should eq lease
        The contents of file "$work/lists" should eq 4
        The value "$(grep -c 's2 26379 SENTINEL REPLICAS' "$calls")" should eq 6
        The contents of file "$work/samples" should eq 3
        The value "$(lease_state)" should eq closed
      End
    End

    Context "failed RESET or convergence"
      Parameters:value reset_err reset_zero timeout still_wrong changed_epoch lost_peer
      It "does not flush or reset another Sentinel ($1)"
        scenario=$1
        When run prune_main
        The status should eq 20
        The stdout should include "stop:"
        The stdout should not include "secret"
        The value "$(writes)" should eq "$(printf 'lease\ns0 RESET')"
        The value "$(verify_timing)" should eq ""
        The value "$(lease_state)" should eq closed
      End
    End

    Context "stop after one target"
      Parameters:value flush_err post_epoch post_address lost_after_first slow_flush
      It "does not touch the next Sentinel ($1)"
        scenario=$1
        When run prune_main
        The status should eq 20
        The stdout should include "stop:"
        The stdout should not include "secret"
        The value "$(writes)" should eq "$(printf 'lease\ns0 RESET\ns0 FLUSHCONFIG')"
        The value "$(verify_timing)" should eq ""
      End
    End

    It "allows a RESET at 260s, 24s convergence and 10s of flush and verification"
      scenario=boundary
      When run prune_main
      The status should eq 20
      The stdout should include "reset s0 converged"
      The stdout should include "stop:"
      The value "$(writes)" should eq "$(printf 'lease\ns0 RESET\ns0 FLUSHCONFIG')"
      The contents of file "$calls" should include "26000 s0 26379 SENTINEL RESET vk"
      The contents of file "$work/elapsed" should eq 29400
      The value "$(verify_timing)" should eq ""
    End

    It "ignores all arguments without connecting"
      When run prune_main --apply
      The status should be success
      The contents of file "$calls" should eq ""
      The stdout should include "skip:"
    End

    It "ignores arguments before sourcing the mounted library"
      When run "$SHELLSPEC_SHELL" ../scripts/valkey-sentinel-prune.sh extra
      The status should be success
      The stdout should include "skip:"
      The stderr should eq ""
    End

    It "does nothing in standalone mode"
      SENTINEL_COMPONENT_NAME=""
      When run prune_main
      The status should be success
      The contents of file "$calls" should eq ""
      The stdout should include "skip:"
    End

    It "refuses a wildcard monitor name"
      VALKEY_COMPONENT_NAME="*"
      When run prune_main
      The status should be success
      The contents of file "$calls" should eq ""
      The stdout should include "skip:"
    End
  End
End

Describe "valkey-start.sh pruning contract"
  Include ../scripts/valkey-start.sh
  timeout() { echo "$*" >> "$calls"; }
  /scripts/valkey-sentinel-prune.sh() { echo "prune $#" >> "$calls"; }
  launch() {
    calls="$SHELLSPEC_TMPBASE/prune-start"
    : > "$calls"
    SENTINEL_COMPONENT_NAME=$1 SENTINEL_POD_FQDN_LIST=$2 start_sentinel_prune_daemon || return 1
    wait
    cat "$calls"
  }

  It "launches one daemon without arguments or an outer timeout"
    When call launch sentinel s0,s1,s2
    The status should be success
    The output should eq "prune 0"
  End

  Context "missing Sentinel configuration"
    Parameters
      'missing' s0
      sentinel 'missing'
      'missing' 'missing'
    End
    It "returns success without a background task ($1, $2)"
      When call launch "${1%missing}" "${2%missing}"
      The status should be success
      The output should eq ""
    End
  End
End
