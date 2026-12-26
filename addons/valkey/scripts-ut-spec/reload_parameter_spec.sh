# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "reload_parameter_spec.sh requires bash 4 or higher."
  exit 0
fi

Describe "Valkey reload-parameter.sh"
  setup() {
    fakebin=$(mktemp -d)
    export PATH="$fakebin:$PATH" CALLS="$fakebin/calls"
    : > "$CALLS"
    unset VALKEY_DEFAULT_PASSWORD VALKEY_CLI_TLS_ARGS SERVICE_PORT PHY_MEMORY
    unset SET_REPLY SET_STATUS GET_STATUS GET_FRAME READBACK
    export VALKEY_SERVER_VERSION="Valkey server v=8.1.0"
    cat > "$fakebin/timeout" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$CALLS"
shift
exec "$@"
SH
    cat > "$fakebin/valkey-cli" <<'SH'
#!/bin/sh
while [ "$1" != CONFIG ] && [ "$#" -gt 0 ]; do shift; done
case "$2" in
  SET)
    [ "$#" -eq 4 ] || exit 1
    printf '%s\n' "${SET_REPLY-OK}"
    exit "${SET_STATUS:-0}" ;;
  GET)
    echo 'secret-value secret-password /private/client' >&2
    if [ "${GET_FRAME+x}" ]; then
      printf '%s' "$GET_FRAME"
    else
      printf '%s\n%s\n' "$3" "$READBACK"
    fi
    exit "${GET_STATUS:-0}" ;;
  *) exit 1 ;;
esac
SH
    chmod +x "$fakebin/timeout" "$fakebin/valkey-cli"
    base='valkey-cli --no-auth-warning -h 127.0.0.1 -p 6379'
  }
  cleanup() { rm -rf "$fakebin"; }
  BeforeEach setup
  AfterEach cleanup

  bad_count() {
    case "$1" in
      zero) bash ../scripts/reload-parameter.sh ;;
      empty) bash ../scripts/reload-parameter.sh "" ;;
      extra) bash ../scripts/reload-parameter.sh secret-key secret-value extra ;;
    esac
  }
  Describe "argument validation"
    Parameters
      zero
      empty
      extra
    End
    It "rejects $1 arguments without echoing argv"
      When run bad_count "$1"
      The status should equal 1
      The stdout should be blank
      The stderr should equal "invalid reconfigure argument count"
      The file "$CALLS" should be empty file
    End
  End

  Describe "untrusted parameter names"
    Parameters
      with_space 'secret key'
      with_at_sign 'secret@key'
      with_linefeed $'secret-key\n'
      with_cr $'secret\rkey'
      over_64_chars '12345678901234567890123456789012345678901234567890123456789012345'
    End
    It "rejects malformed names without echoing them"
      When run bash ../scripts/reload-parameter.sh "$2" secret-value
      The status should equal 112
      The stdout should be blank
      The stderr should equal "invalid parameter name format"
      The file "$CALLS" should be empty file
    End
  End

  Describe "online removal"
    Parameters
      min-replicas-to-write 0
      notify-keyspace-events ''
      activedefrag no
      lazyfree-lazy-eviction no
      lazyfree-lazy-expire no
      lazyfree-lazy-server-del no
      lazyfree-lazy-user-del no
      replica-lazy-flush no
      maxmemory 0 0
      maxmemory 0 -1
      maxmemory 0 invalid
      maxmemory 0
    End
    It "resets $1 and verifies its default"
      export READBACK="$2" PHY_MEMORY="${3-}"
      When run bash ../scripts/reload-parameter.sh "$1"
      The status should equal 0
      The stdout should be blank
      The stderr should be blank
      The contents of file "$CALLS" should equal "15 $base CONFIG SET $1 $2
10 $base --raw CONFIG GET $1"
    End
  End

  It "keeps maxmemory when the template computes a positive memory limit"
    export PHY_MEMORY=1073741824
    When run bash ../scripts/reload-parameter.sh MAXMEMORY
    The status should equal 0
    The stderr should be blank
    The file "$CALLS" should be empty file
  End

  check_retained_parameters() {
    local key count=0
    while read -r key; do
      case "$key" in
        activedefrag|lazyfree-lazy-*|replica-lazy-flush|maxmemory|min-replicas-to-write|notify-keyspace-events) continue ;;
      esac
      bash ../scripts/reload-parameter.sh "$key" || return 1
      ((count += 1))
    done < <(awk '/^  dynamicParameters:/{p=1;next} /^  parametersSchema:/{exit} p && $1=="-"{print $2}' ../templates/paramsdef.yaml)
    [ "$count" -eq 46 ]
  }
  It "retains all 46 other dynamic parameters without contacting the server"
    When run check_retained_parameters
    The status should equal 0
    The stdout should be blank
    The stderr should be blank
    The file "$CALLS" should be empty file
  End

  Describe "non-dynamic removal"
    Parameters
      bind
      cluster-enabled
      test-key
    End
    It "rejects removal of $1"
      When run bash ../scripts/reload-parameter.sh "$1"
      The status should equal 112
      The stderr should equal "$1: online removal unsupported for non-dynamic parameter"
      The file "$CALLS" should be empty file
    End
  End

  It "uses the normalized key, credentials, TLS and port for both calls"
    export VALKEY_DEFAULT_PASSWORD='secret password' VALKEY_CLI_TLS_ARGS='--tls --cacert /private/ca'
    export SERVICE_PORT=6380 READBACK=allkeys-lru
    base='valkey-cli --no-auth-warning -h 127.0.0.1 -p 6380 -a secret password --tls --cacert /private/ca'
    When run bash ../scripts/reload-parameter.sh MAXMEMORY_POLICY allkeys-lru
    The status should equal 0
    The stdout should be blank
    The stderr should be blank
    The contents of file "$CALLS" should equal "15 $base CONFIG SET maxmemory-policy allkeys-lru
10 $base --raw CONFIG GET maxmemory-policy"
  End

  Describe "explicit values"
    Parameters
      raw_empty '' ''
      quoted_empty '""' ''
      quoted_pair '"900 1 300 10"' '900 1 300 10'
      unclosed_quote '"quoted' '"quoted'
      single_quote_char '"' '"'
    End
    It "passes a single value after removing a complete pair of quotes"
      export READBACK="$3"
      When run bash ../scripts/reload-parameter.sh save "$2"
      The status should equal 0
      The stderr should be blank
      The contents of file "$CALLS" should equal "15 $base CONFIG SET save $3
10 $base --raw CONFIG GET save"
    End
  End

  Describe "sanitized SET failures"
    Parameters
      'ERR Unknown option' 112 'CONFIG SET rejected: unknown or immutable parameter'
      "ERR can't set" 112 'CONFIG SET rejected: unknown or immutable parameter'
      'ERR not allowed' 112 'CONFIG SET rejected: unknown or immutable parameter'
      'ERR value out of range' 112 'CONFIG SET rejected: value out of range or bad format'
      'ERR expected integer' 112 'CONFIG SET rejected: value out of range or bad format'
      'ERR invalid memory' 112 'CONFIG SET rejected: value out of range or bad format'
      'ERR Invalid argument' 112 'CONFIG SET rejected: invalid argument'
      'ERR Invalid save' 112 'CONFIG SET rejected: invalid argument'
      'ERR invalid policy' 112 'CONFIG SET rejected: invalid argument'
      'ERR other' 112 'CONFIG SET rejected by engine'
      NOAUTH 1 'valkey authentication or permission check failed'
      WRONGPASS 1 'valkey authentication or permission check failed'
      NOPERM 1 'valkey authentication or permission check failed'
      LOADING 1 'valkey engine temporarily busy or loading'
      BUSY 1 'valkey engine temporarily busy or loading'
      MASTERDOWN 1 'valkey engine temporarily busy or loading'
      unexpected 1 'CONFIG SET returned unexpected response'
      'ERR unknown' 1 'CONFIG SET timed out or client connection failed' 124
      disconnected 1 'CONFIG SET timed out or client connection failed' 1
    End
    It "classifies $1 without leaking client output or proceeding to GET"
      export SET_REPLY="$1 secret-value secret-password /private/client" SET_STATUS="${4:-0}"
      export VALKEY_DEFAULT_PASSWORD=secret-password
      When run bash ../scripts/reload-parameter.sh TEST_KEY secret-value
      The status should equal "$2"
      The stdout should be blank
      The stderr should equal "test-key: $3"
      The contents of file "$CALLS" should equal "15 $base -a secret-password CONFIG SET test-key secret-value"
    End
  End

  It "keeps the longest rejection with a 64-byte key within 120 bytes"
    key=1234567890123456789012345678901234567890123456789012345678901234
    export SET_REPLY='ERR invalid integer secret-value'
    When run bash ../scripts/reload-parameter.sh "$key" secret-value
    The status should equal 112
    The stdout should be blank
    The stderr should equal "$key: CONFIG SET rejected: value out of range or bad format"
    The length of stderr should equal 119
  End

  It "emits only the fallback diagnostic when interrupted during SET"
    cat > "$fakebin/timeout" <<'SH'
#!/bin/sh
echo 'secret-value /private/client' >&2
kill -TERM "$ACTION_PID"
SH
    When run bash -c 'export ACTION_PID=$$; exec bash ../scripts/reload-parameter.sh save secret-value'
    The status should equal 1
    The stdout should be blank
    The stderr should equal "reconfigure action terminated unexpectedly"
  End

  Describe "GET failures"
    Parameters
      empty_frame '' 0
      single_line_frame $'save\n' 0
      extra_line_frame $'save\n\nextra\n' 0
      mismatched_key_frame $'other\n\n' 0
      timeout_exit_124 $'save\n\n' 124
      error_exit_1 $'save\n\n' 1
    End
    It "rejects bad frames and client failures even with matching empty values"
      export GET_FRAME="$2" GET_STATUS="$3"
      When run bash ../scripts/reload-parameter.sh save ""
      The status should equal 1
      The stdout should be blank
      The stderr should equal "save: CONFIG GET verification failed"
    End
  End

  Describe "readback normalization"
    Parameters
      maxmemory 64mb 67108864
      maxmemory 1g 1000000000
      maxmemory 100k 100000
      maxmemory 512b 512
      maxmemory 1KB 1024
      maxmemory 1M 1000000
      maxmemory 1Gb 1073741824
      maxmemory 1t 1000000000000
      maxmemory 1TB 1099511627776
      maxmemory 123456789012B 123456789012
      maxmemory 1099511627776 1099511627776
      save $' 900  1\t300 10 ' '900 1 300 10'
      test-key 'a\tb' 'a\tb'
    End
    It "matches $1 $2 with $3"
      export READBACK="$3"
      When run bash ../scripts/reload-parameter.sh "$1" "$2"
      The status should equal 0
      The stdout should be blank
      The stderr should be blank
    End
  End

  Describe "readback mismatches"
    Parameters
      maxmemory 1234567890123b 1234567890123
      maxmemory 512bb 0
      maxmemory 0 00
      maxmemory 1000000000000000001 1000000000000000002
      save '' 0
      save 0 ''
      test-key 'a  b' 'a b'
      test-key secret-value secret-password
    End
    It "rejects unequal $1 values without echoing them"
      export READBACK="$3"
      When run bash ../scripts/reload-parameter.sh "$1" "$2"
      The status should equal 1
      The stdout should be blank
      The stderr should equal "$1: CONFIG GET readback value mismatch"
    End
  End

  Describe "keyspace notifications"
    Parameters
      8.1 Ex xE 0
      8.1 'g$lshzxetdK' AK 0
      8.1 AmnK AnKm 0
      8.1 AmK AK 1
      8.1 AnK AK 1
      9.0 Ex xE 0
      9.0 'g$lshzxetdK' AK 0
      9.0 AmnK AnKm 0
      9.0 AmK AK 1
      9.0 AnK AK 1
      9.0 pK Kp 1
      9.2 'g$lshzxetdpK' AK 0
      9.2 AK 'g$lshzxetdK' 1
      9.2 AK 'g$lshzxetdpK' 0
      9.2 KZ ZK 1
      10.0 KAA 'g$lshzxetdpK' 0
    End
    It "checks the exact event set for $2 on Valkey $1"
      export VALKEY_SERVER_VERSION="Valkey server v=$1.0" READBACK="$3"
      When run bash ../scripts/reload-parameter.sh notify-keyspace-events "$2"
      The status should equal "$4"
      The stdout should be blank
      if [ "$4" = 0 ]; then
        The stderr should be blank
      else
        The stderr should equal "notify-keyspace-events: CONFIG GET readback value mismatch"
      fi
    End
  End
End
