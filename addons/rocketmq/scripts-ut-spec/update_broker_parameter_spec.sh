# shellcheck shell=sh

Describe "Broker parameter updates"
  script=../reloader/update-broker-parameter.sh
  success='update broker config success, 127.0.0.1:10911'
  key128=$(printf 'k%0127d' 0)

  setup_admin() {
    tmp=$(mktemp -d) || return
    export ROCKETMQ_HOME="$tmp" ROCKETMQ_VERSION=unused
    export BROKER_PORT=10911 NAMESRV_PORT=9876 ALL_NAMESRV_FQDN=ns-0
    export admin_stdout="$success" admin_status=0
    unset __SOURCED__
    mkdir "$tmp/bin" || return
    cat > "$tmp/bin/mqadmin" <<'STUB'
#!/bin/sh
printf '%s\n' "$#" "$@" "$NAMESRV_ADDR" "$PATH" > "$ROCKETMQ_HOME/call"
printf 'java.lang.Exception: sentinel-secret\n\tat Broker.update\n%s\n' \
  'update broker config success, 127.0.0.1:10911' >&2
printf 'sentinel-secret\n' >&3
printf '%s' "$admin_stdout"
exit "$admin_status"
STUB
    chmod +x "$tmp/bin/mqadmin"
  }

  cleanup_admin() {
    rm -rf "${tmp:?}"
  }
  BeforeEach 'setup_admin'
  AfterEach 'cleanup_admin'

  # Compare bytes, including the final newline that command substitution strips.
  check_update() {
    expected_status=$1
    expected_error=$2
    shift 2
    actual_status=0
    "$SHELLSPEC_SHELL" "$script" "$@" > "$tmp/out" 2> "$tmp/err" || actual_status=$?
    if [ "$actual_status" != "$expected_status" ]; then
      printf 'expected status %s, got %s\n' "$expected_status" "$actual_status" >&2
      return 1
    fi
    [ ! -s "$tmp/out" ] || return 1
    if [ -n "$expected_error" ]; then
      [ "$(wc -c < "$tmp/err")" -le 200 ] || return 1
      printf '%s\n' "$expected_error" | cmp - "$tmp/err" || return 1
    else
      [ ! -s "$tmp/err" ] || return 1
    fi
  }

  check_success() {
    check_update 0 '' "$1" "$2" || return
    printf '%s\n' 7 updateBrokerConfig -b "127.0.0.1:$BROKER_PORT" -k "$1" -v "$2" \
      "$3" "$PATH:/opt/java/openjdk/bin" | cmp - "$tmp/call"
  }

  It "exports single and multiple NameServers and accepts only a complete success line amid noise"
    check_addresses() {
      check_success traceTopicEnable true ns-0:9876 || return
      ALL_NAMESRV_FQDN=ns-0,ns-1,ns-2
      admin_stdout="sentinel-secret
$success
more logs"
      check_success maxMessageSize 4194304 'ns-0:9876;ns-1:9876;ns-2:9876'
    }
    When call check_addresses
    The status should be success
  End

  It "preserves empty values, special characters and valid key boundaries"
    check_values() {
      for value in '' 'a  b' "'quoted'" 'a="b";*' '-1'; do
        check_success msgTraceTopicName "$value" ns-0:9876 || return
      done
      check_success _a.0-b x ns-0:9876 || return
      check_success "$key128" x ns-0:9876
    }
    When call check_values
    The status should be success
  End

  It "resolves the version path when ROCKETMQ_HOME is absent"
    version_path() (
      __SOURCED__=true
      . "$script"
      unset ROCKETMQ_HOME
      ROCKETMQ_VERSION=4.9.6
      resolve_mqadmin
      printf '%s\n' "$mqadmin_bin"
    )
    When call version_path
    The status should be success
    The output should eq '/home/rocketmq/rocketmq-4.9.6/bin/mqadmin'
  End

  It "rejects missing or unsafe names locally without echoing input"
    check_names() {
      check_update 112 'missing parameter name' || return
      check_update 112 'missing parameter name' '' || return
      check_update 112 'missing parameter name' '' true || return
      for key in 'bad key' "bad
key" "$(printf 'bad\001key')" 0bad -k .a secret=123 a:b a/b é "$key128"x; do
        check_update 112 'invalid parameter name' "$key" sentinel-secret || return
      done
    }
    When call check_names
    The status should be success
    The path "$tmp/call" should not be exist
  End

  It "rejects removal and extra arguments even if the environment is missing"
    check_arity() {
      unset BROKER_PORT
      for key in traceTopicEnable "$key128"; do
        check_update 112 "$key: online parameter removal is unsupported by RocketMQ" "$key" || return
      done
      check_update 112 'traceTopicEnable: expected key and value arguments' traceTopicEnable true extra-secret
    }
    When call check_arity
    The status should be success
    The path "$tmp/call" should not be exist
  End

  check_unknown() {
    check_update 1 "traceTopicEnable: $1" traceTopicEnable sentinel-secret
  }

  It "validates decimal ports while preserving leading zeros in addresses and confirmation"
    check_padded_ports() {
      NAMESRV_PORT=09876
      for BROKER_PORT in 010911 08 000001 065535; do
        admin_stdout="update broker config success, 127.0.0.1:$BROKER_PORT"
        check_success traceTopicEnable true ns-0:09876 || return
      done
      BROKER_PORT=010911
      admin_stdout="$success"
      check_unknown 'mqadmin updateBrokerConfig did not confirm success'
    }
    When call check_padded_ports
    The status should be success
  End

  It "treats invalid broker and NameServer endpoints as unknown"
    check_endpoints() {
      for BROKER_PORT in '' '10911*' abc 0 0000 65536 065536 70000 12345678901234567890; do
        check_unknown 'invalid or missing BROKER_PORT' || return
      done
      BROKER_PORT=10911
      for NAMESRV_PORT in '' abc 0 0000 65536 065536; do
        check_unknown 'invalid or missing NameServer address environment' || return
      done
      NAMESRV_PORT=9876
      for ALL_NAMESRV_FQDN in '' ,ns ns, ns,,ns 'ns ns' 'ns;ns' "ns
ns"; do
        check_unknown 'invalid or missing NameServer address environment' || return
      done
    }
    When call check_endpoints
    The status should be success
    The path "$tmp/call" should not be exist
  End

  It "handles missing environment, non-executable files, missing files and directories"
    check_binary() {
      chmod -x "$tmp/bin/mqadmin" || return
      check_unknown 'mqadmin binary is not executable' || return
      rm "$tmp/bin/mqadmin" || return
      check_unknown 'mqadmin binary is not executable' || return
      mkdir "$tmp/bin/mqadmin" || return
      check_unknown 'mqadmin binary is not executable' || return
      unset ROCKETMQ_HOME ROCKETMQ_VERSION
      check_unknown 'missing RocketMQ home or version environment'
    }
    When call check_binary
    The status should be success
    The path "$tmp/call" should not be exist
  End

  It "maps every nonzero mqadmin status to unknown even with a success line"
    check_exits() {
      admin_stdout="sentinel-secret
$success"
      for admin_status in 1 127 112; do
        check_unknown 'mqadmin updateBrokerConfig execution failed' || return
      done
    }
    When call check_exits
    The status should be success
    The path "$tmp/call" should be exist
  End

  It "ignores success on stderr, wrong ports and partial stdout matches"
    check_confirmation() {
      for admin_stdout in '' sentinel-secret "${success}0" "${success%1}2" "prefix $success" "$success suffix"; do
        check_unknown 'mqadmin updateBrokerConfig did not confirm success' || return
      done
    }
    When call check_confirmation
    The status should be success
    The path "$tmp/call" should be exist
  End

  It "sanitizes unexpected shell errors and never reports a rejection"
    unexpected_error() (
      __SOURCED__=true
      . "$script"
      resolve_mqadmin() { : "${missing_var:?sentinel-secret}"; }
      unset missing_var
      update_broker_parameter traceTopicEnable true
    )
    When run unexpected_error
    The status should eq 1
    The output should be blank
    The error should eq 'traceTopicEnable: unexpected internal error during parameter update'
  End
End
