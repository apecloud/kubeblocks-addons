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
    unset SET_REPLY SET_STATUS GET_STATUS GET_FRAME READBACK STATE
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
    [ -z "${STATE:-}" ] || printf '%s' "$4" > "$STATE/$3"
    printf '%s\n' "${SET_REPLY-OK}"
    exit "${SET_STATUS:-0}" ;;
  GET)
    echo 'secret-value secret-password /private/client' >&2
    if [ "${GET_FRAME+x}" ]; then
      printf '%s' "$GET_FRAME"
    elif [ -n "${STATE:-}" ]; then
      printf '%s\n%s\n' "$3" "$(cat "$STATE/$3")"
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
      lazyfree-lazy-eviction yes
      lazyfree-lazy-expire yes
      lazyfree-lazy-server-del yes
      lazyfree-lazy-user-del yes
      replica-lazy-flush yes
      maxmemory-samples 5
      appendonly no
      hash-max-listpack-entries 512
      maxmemory 0 1073741824
      maxmemory 0 0
      maxmemory 0 -1
      maxmemory 0 invalid
      maxmemory 0
    End
    It "restores the engine default for $1 and verifies it"
      export READBACK="$2" PHY_MEMORY="${3-}"
      When run bash ../scripts/reload-parameter.sh "$1"
      The status should equal 0
      The stdout should be blank
      The stderr should be blank
      The contents of file "$CALLS" should equal "15 $base CONFIG SET $1 $2
10 $base --raw CONFIG GET $1"
    End
  End

  It "rejects maxclients removal because startup adjusts it"
    When run bash ../scripts/reload-parameter.sh maxclients
    The status should equal 112
    The stderr should equal "maxclients: online removal unsupported: startup value varies"
    The file "$CALLS" should be empty file
  End

  # Startup values when the key is absent from valkey.conf.
  declare -A engine_default=(
    [acllog-max-len]=128 [activedefrag]=no [active-defrag-cycle-max]=25
    [active-defrag-cycle-min]=1 [active-defrag-ignore-bytes]=104857600
    [active-expire-effort]=1 [appendfsync]=everysec [appendonly]=no
    [auto-aof-rewrite-min-size]=67108864 [auto-aof-rewrite-percentage]=100
    [hash-max-listpack-entries]=512 [hash-max-listpack-value]=64
    [hll-sparse-max-bytes]=3000
    [lazyfree-lazy-eviction]=yes [lazyfree-lazy-expire]=yes
    [lazyfree-lazy-server-del]=yes [lazyfree-lazy-user-del]=yes
    [lfu-decay-time]=1 [lfu-log-factor]=10 [list-compress-depth]=0
    [list-max-listpack-size]=-2 [loglevel]=notice [maxmemory]=0
    [maxmemory-policy]=noeviction [maxmemory-samples]=5
    [min-replicas-max-lag]=10 [min-replicas-to-write]=0
    [notify-keyspace-events]='' [proto-max-bulk-len]=536870912
    [rdb-del-sync-files]=no [rdbcompression]=yes
    [replica-lazy-flush]=yes [replica-priority]=100 [replica-read-only]=yes
    [replica-serve-stale-data]=yes [repl-backlog-size]=10485760
    [repl-backlog-ttl]=3600 [repl-disable-tcp-nodelay]=no
    [repl-diskless-load]=disabled [repl-diskless-sync]=yes
    [repl-diskless-sync-delay]=5 [repl-timeout]=60 [save]='3600 1 300 100 60 10000'
    [set-max-intset-entries]=512 [set-max-listpack-entries]=128 [set-max-listpack-value]=64
    [slowlog-log-slower-than]=10000 [slowlog-max-len]=128
    [stop-writes-on-bgsave-error]=yes [tcp-keepalive]=300 [timeout]=0
    [zset-max-listpack-entries]=128 [zset-max-listpack-value]=64
  )
  check_startup_restore() {
    local key expected count=0
    STATE="$fakebin/state"
    mkdir "$STATE"
    export STATE
    while read -r key; do
      [ "$key" = maxclients ] && continue
      [ "${engine_default[$key]+x}" ] || { echo "no engine default for $key"; return 1; }
      expected=${engine_default[$key]}
      bash ../scripts/reload-parameter.sh "$key" "changed-$key" &&
        [ "$(cat "$STATE/$key")" = "changed-$key" ] || { echo "set $key"; return 1; }
      bash ../scripts/reload-parameter.sh "$key" &&
        [ "$(cat "$STATE/$key")" = "$expected" ] || { echo "remove $key"; return 1; }
      ((count += 1))
    done < <(awk '/^  dynamicParameters:/{p=1;next} /^  parametersSchema:/{exit} p && $1=="-"{print $2}' ../templates/paramsdef.yaml)
    echo "$count"
  }
  It "restores every removable dynamic parameter to its engine default"
    When run check_startup_restore
    The status should equal 0
    The stdout should equal 53
    The stderr should be blank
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

  Describe "reset with a template value"
    Parameters
      appendonly yes
      hash-max-listpack-entries 128
      maxmemory 858993459
    End
    It "applies and verifies the supplied $1 value"
      export READBACK="$2"
      When run bash ../scripts/reload-parameter.sh "$1" "$2"
      The status should equal 0
      The stdout should be blank
      The stderr should be blank
      The contents of file "$CALLS" should equal "15 $base CONFIG SET $1 $2
10 $base --raw CONFIG GET $1"
    End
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
      "ERR CONFIG SET failed (possibly related to argument 'x') - argument must be 'yes' or 'no'" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - argument must be between 1 and 64 inclusive" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - argument couldn't be parsed into an integer" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - argument(s) must be one of the following: a, b" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - percentage argument must be less or equal to 100" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - Invalid save parameters" 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - Invalid event class character. Use 'Ag\$lshzxeKEtmdnp'." 112 'CONFIG SET rejected: invalid value'
      "ERR CONFIG SET failed (possibly related to argument 'x') - Unable to turn on AOF. Check server logs." 1 'CONFIG SET failed in engine'
      "ERR CONFIG SET failed (possibly related to argument 'x')" 1 'CONFIG SET failed in engine'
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
    When run bash ../scripts/reload-parameter.sh "$key"
    The status should equal 112
    The stdout should be blank
    The stderr should equal "$key: online removal unsupported for non-dynamic parameter"
    The length of stderr should equal 118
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
      save '0900 01' '900 1'
      save '0 0' '0 0'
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

  Describe "reload-config.sh forwarding"
    mount_scripts() {
      mkdir "$fakebin/scripts"
      cp ../scripts/reload-config.sh ../scripts/reload-parameter.sh "$fakebin/scripts/"
      chmod 0555 "$fakebin/scripts/"*.sh
    }
    BeforeEach mount_scripts

    It "forwards a removal without adding a value"
      export READBACK=no
      When run sh "$fakebin/scripts/reload-config.sh" appendonly
      The status should equal 0
      The stdout should be blank
      The stderr should be blank
      The contents of file "$CALLS" should equal "15 $base CONFIG SET appendonly no
10 $base --raw CONFIG GET appendonly"
    End

    It "propagates the maxclients removal rejection"
      When run sh "$fakebin/scripts/reload-config.sh" maxclients
      The status should equal 112
      The stdout should be blank
      The stderr should equal "maxclients: online removal unsupported: startup value varies"
      The file "$CALLS" should be empty file
    End

    Describe "explicit values"
      Parameters
        appendonly yes
        save ''
      End
      It "preserves the second argument for $1"
        export READBACK="$2"
        When run sh "$fakebin/scripts/reload-config.sh" "$1" "$2"
        The status should equal 0
        The stdout should be blank
        The stderr should be blank
        The contents of file "$CALLS" should equal "15 $base CONFIG SET $1 $2
10 $base --raw CONFIG GET $1"
      End
    End

    It "propagates a sanitized rejection"
      export SET_REPLY="ERR Invalid save parameters secret-value"
      When run sh "$fakebin/scripts/reload-config.sh" save secret-value
      The status should equal 112
      The stdout should be blank
      The stderr should equal "save: CONFIG SET rejected: invalid value"
    End

    It "propagates a sanitized readback mismatch"
      export READBACK=secret-readback
      When run sh "$fakebin/scripts/reload-config.sh" save secret-value
      The status should equal 1
      The stdout should be blank
      The stderr should equal "save: CONFIG GET readback value mismatch"
    End
  End
End
