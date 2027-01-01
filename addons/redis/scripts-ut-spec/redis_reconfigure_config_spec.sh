# shellcheck shell=bash
# shellcheck disable=SC2034
# shellcheck disable=SC2154

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_reconfigure_config_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# Helper: extract CONFIG SET/GET key from redis-cli args
_redis_cli_last_key() {
  local n=$#
  local key="${!n}"
  echo "$key"
}

# Helper: extract CONFIG operation (SET or GET) from redis-cli args
_redis_cli_operation() {
  for arg in "$@"; do
    case "$arg" in
      CONFIG) local found=1 ;;
      SET|GET) [ "${found:-}" = "1" ] && echo "$arg" && return ;;
    esac
  done
}

Describe "Redis Reconfigure Config (argv-based)"
  Include ../scripts/redis-reconfigure-config.sh

  setup_trace() {
    trace_dir=$(mktemp -d)
    calls="$trace_dir/calls"
    : > "$calls"
    service_port=6379
    unset SERVICE_PORT REDIS_CLI_TLS_CMD REDIS_DEFAULT_PASSWORD REDISCLI_AUTH
  }

  cleanup_trace() {
    rm -rf "$trace_dir"
    unset REDIS_DEFAULT_PASSWORD REDISCLI_AUTH REDIS_CLI_TLS_CMD
  }

  short_diagnostic() {
    local LC_ALL=C
    [[ -n "$short_diagnostic" && "$short_diagnostic" != *$'\n'* && ${#short_diagnostic} -lt 140 ]]
  }

  Describe "format_key_label()"
    Parameters
      simple maxclients maxclients
      dash -n -n
      normal "client-output-buffer-limit normal" "client-output-buffer-limit normal"
      replica "client-output-buffer-limit replica" "client-output-buffer-limit replica"
      slave "client-output-buffer-limit slave" "client-output-buffer-limit slave"
      pubsub "client-output-buffer-limit pubsub" "client-output-buffer-limit pubsub"
      extra "client-output-buffer-limit normal secret" client-output-buffer-limit
      save "save 900" "save 900"
      limit "save 1234567890" "save 1234567890"
      overflow "save 12345678901" save
      mixed "save 1x" save
      master "masterauth 998877" masterauth
      password "requirepass s3cret" requirepass
      special 'bad$key s3cret' "<invalid-key>"
      newline $'bad\nkey' "<invalid-key>"
      empty "" "<invalid-key>"
      leading " secret" "<invalid-key>"
      long "01234567890123456789012345678901234567890123456789012345678901234" "<invalid-key>"
    End

    It "prints only the safe label ($1)"
      When call format_key_label "$2"
      The stdout should eq "$3"
      The stderr should be blank
    End
  End

  Describe "to_bytes()"
    It "passes plain numbers through"
      When call to_bytes "67108864"
      The output should eq "67108864"
    End

    It "converts kb to bytes"
      When call to_bytes "64kb"
      The output should eq "65536"
    End

    It "converts KB to bytes"
      When call to_bytes "64KB"
      The output should eq "65536"
    End

    It "converts mb to bytes"
      When call to_bytes "64mb"
      The output should eq "67108864"
    End

    It "converts gb to bytes"
      When call to_bytes "1gb"
      The output should eq "1073741824"
    End

    It "converts GB to bytes"
      When call to_bytes "2GB"
      The output should eq "2147483648"
    End

    It "passes non-numeric strings through"
      When call to_bytes "yes"
      The output should eq "yes"
    End
  End

  Describe "memory suffixes and invalid prefixes"
    Parameters
      2k 2000
      2K 2000
      2m 2000000
      2M 2000000
      3g 3000000000
      3G 3000000000
      2b 2
      2B 2
      2MB 2097152
      3gb 3221225472
      Kg Kg
      1.5gb 1.5gb
      08mb 08mb
    End

    It "only converts integer sizes with valid prefixes"
      When call to_bytes "$1"
      The output should eq "$2"
    End
  End

  Describe "normalize_tokens()"
    It "passes plain numbers through"
      When call normalize_tokens "replica 268435456 67108864 60"
      The output should eq "replica 268435456 67108864 60"
    End

    It "converts memory units to bytes"
      When call normalize_tokens "replica 256mb 64mb 60"
      The output should eq "replica 268435456 67108864 60"
    End

    It "handles mixed units"
      When call normalize_tokens "pubsub 32mb 8mb 60"
      The output should eq "pubsub 33554432 8388608 60"
    End

    It "passes all-zero tuple through"
      When call normalize_tokens "normal 0 0 0"
      The output should eq "normal 0 0 0"
    End
  End

  Describe "values_match()"
    It "matches identical strings"
      When call values_match "100" "100"
      The status should be success
    End

    It "rejects different strings"
      When call values_match "100" "200"
      The status should be failure
    End

    It "matches memory format 1gb vs bytes"
      When call values_match "1073741824" "1gb"
      The status should be success
    End

    It "matches memory format bytes vs 1GB"
      When call values_match "1073741824" "1GB"
      The status should be success
    End

    It "matches memory format 64mb vs bytes"
      When call values_match "67108864" "64mb"
      The status should be success
    End

    It "distinguishes decimal megabytes from binary megabytes"
      When call values_match "2m" "2097152"
      The status should be failure
    End

    It "rejects mismatched byte values"
      When call values_match "67108864" "1gb"
      The status should be failure
    End

    It "matches identical non-numeric strings"
      When call values_match "yes" "yes"
      The status should be success
    End

    It "rejects different non-numeric strings"
      When call values_match "yes" "no"
      The status should be failure
    End
  End

  Describe "apply_parameter()"
    Before "setup_trace"
    After "cleanup_trace"

    Context "successful CONFIG SET with matching readback"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            local key
            key=$(_redis_cli_last_key "$@")
            case "$key" in
              maxclients) printf 'maxclients\n10003\n' ;;
              maxmemory) printf 'maxmemory\n1073741824\n' ;;
              hz) printf 'hz\n25\n' ;;
            esac
            return 0 ;;
        esac
      }

      It "applies maxclients and verifies readback"
        When call apply_parameter "maxclients" "10003"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End

      It "applies hz and verifies readback"
        When call apply_parameter "hz" "25"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "successful CONFIG SET with memory format readback"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            printf 'maxmemory\n1073741824\n'
            return 0 ;;
        esac
      }

      It "matches 1gb value against byte readback"
        When call apply_parameter "maxmemory" "1gb"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "unsuccessful SET replies"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        printf '%s\n' "${op:-unexpected}" >> "$calls"
        printf '%s\n' "$reply"
        printf '%s\n' "$diagnostic" >&2
        return "$cli_status"
      }

      Context "server errors"
        Parameters
          formatted "(error) ERR private" 0 ERR
          noauth "(error) NOAUTH private" 0 NOAUTH
          wrongpass "(error) WRONGPASS private" 1 WRONGPASS
          noperm "(error) NOPERM private" 0 NOPERM
          denied "(error) DENIED private" 0 DENIED
          invalid "(error) private-request" 0 "server error"
          long "(error) ABCDEFGHIJKLMNOPQRSTUVWXY private" 0 "server error"
          ERR "ERR private-request" 0 ERR
          NOAUTH "NOAUTH private-request" 0 NOAUTH
          WRONGPASS "WRONGPASS private-request" 0 WRONGPASS
          NOPERM "NOPERM private-request" 0 NOPERM
          client-error "NOAUTH private-request" 1 NOAUTH
        End

        It "rejects server errors without calling GET ($1)"
          reply="$2" cli_status="$3" diagnostic="private-warning"
          export REDIS_DEFAULT_PASSWORD="private-password"
          init_reconfigure_env
          When call apply_parameter "masterauth" "private-request"
          The status should eq 112
          The stdout should be blank
          The stderr should eq "ERROR: CONFIG SET masterauth rejected ($4)"
          The stderr should satisfy short_diagnostic
          The contents of file "$calls" should eq SET
        End
      End

      Context "ambiguous replies"
        Parameters
          empty "" 0 "" "unexpected reply"
          lowercase "error private-request" 0 "" "unexpected reply"
          unknown "ERR1 private-request" 0 "" "unexpected reply"
          unlisted "PRIVATE private-request" 0 "" "unexpected reply"
          extra "OK extra" 0 "" "unexpected reply"
          quoted '"OK"' 0 "" "unexpected reply"
          nonzero "OK" 1 "" "client exit 1"
          connection "" 1 "Connection refused: private" "client exit 1"
          tls "" 1 "TLS error: private" "client exit 1"
        End

        It "reports an unknown outcome without calling GET ($1)"
          reply="$2" cli_status="$3" diagnostic="$4"
          When call apply_parameter "masterauth 998877" "private-request"
          The status should eq 1
          The stdout should be blank
          The stderr should eq "ERROR: CONFIG SET masterauth outcome unknown ($5)"
          The stderr should satisfy short_diagnostic
          The contents of file "$calls" should eq SET
        End
      End

      Context "authentication failures"
        Parameters
          6.2 "private"
          6.2 $'private\nError: Server closed'
          6.2.18 "WRONGPASS private"
          6.2.18 $'WRONGPASS private\nError: Server closed'
          7.4.11 "WRONGPASS private"
          7.4.11 $'WRONGPASS private\nError: Server closed'
          8.6.3 "WRONGPASS private"
          8.6.3 $'WRONGPASS private\nError: Server closed'
        End

        It "reports an unknown outcome for client AUTH failures ($1)"
          reply="" cli_status=1 diagnostic="AUTH failed: $2"
          When call apply_parameter "masterauth" "private-request"
          The status should eq 1
          The stdout should be blank
          The stderr should eq "ERROR: CONFIG SET masterauth outcome unknown (client exit 1)"
          The stderr should satisfy short_diagnostic
          The contents of file "$calls" should eq SET
        End
      End

      It "fits a 64-byte key and 24-byte rejection code in one diagnostic"
        key=0123456789012345678901234567890123456789012345678901234567890123
        reply="(error) ABCDEFGHIJKLMNOPQRSTUVWX private" cli_status=0 diagnostic="private"
        When call apply_parameter "$key" "private"
        The status should eq 112
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET $key rejected (ABCDEFGHIJKLMNOPQRSTUVWX)"
        The stderr should satisfy short_diagnostic
        The contents of file "$calls" should eq SET
      End

      It "reports an unknown AUTH outcome without a usable TMPDIR"
        reply="" cli_status=1 diagnostic="AUTH failed: WRONGPASS private"
        TMPDIR="$trace_dir/missing"
        When call apply_parameter "masterauth" "private-request"
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET masterauth outcome unknown (client exit 1)"
        The stderr should satisfy short_diagnostic
        The contents of file "$calls" should eq SET
      End
    End

    Context "readback validation"
      redis-cli() {
        case "$(_redis_cli_operation "$@")" in
          SET) echo OK ;;
          GET) printf '%s\n' "$reply" ;;
        esac
      }

      Context "missing or incorrect GET key"
        Parameters
          auth-empty "" "NOAUTH Authentication required."
          auth-value "10003" "NOAUTH Authentication required."
          missing-empty "" ""
          missing-value "10003" ""
          wrong-empty "" "wrongkey"
          wrong-value "10003" $'wrongkey\n10003'
        End

        It "rejects the response even when the second line matches ($1)"
          reply="$3"
          When call apply_parameter "maxclients" "$2"
          The status should eq 1
          The stdout should be blank
          The stderr should eq "ERROR: CONFIG GET maxclients returned empty or unexpected key after SET"
          The stderr should satisfy short_diagnostic
        End
      End

      Describe "notify_flags_match()"
        Context "equivalent flags"
          Parameters
            empty "" ""
            reordered Ex xE
            repeated KKExx xKE
            alias KEA AKE
            redundant AKx AK
            redis5-6.0 'Kg$lshzxet' AK
            redis6.2-no-d 'Kg$lshzxet' 'g$lshzxetK'
            redis6.2 'Kg$lshzxetd' AK
            redis7 'KEg$lshzxetdnm' AKEm
            redis8.6 'KEg$lshzxetdnmco' AKEm
          End

          It "matches the same event set ($1)"
            When call notify_flags_match "$3" "$2"
            The status should eq 0
            The stdout should be blank
            The stderr should be blank
          End

          It "confirms matching notify-keyspace-events readback ($1)"
            reply="notify-keyspace-events"$'\n'"$3"
            When call apply_parameter notify-keyspace-events "$2"
            The status should eq 0
            The stdout should eq "OK"
            The stderr should be blank
          End
        End

        Context "different flags"
          Parameters
            unrelated Ex K
            missing-x Ex E
            case-sensitive E e
            missing-m AKm AK
            extra-m AK AKm
            missing-t 'Kg$lshzxe' AK
            missing-d AKd 'g$lshzxetK'
            unexpected-events "" xE
            multiline $'Ex\nxE' xE
          End

          It "distinguishes different event sets ($1)"
            When call notify_flags_match "$3" "$2"
            The status should eq 1
            The stdout should be blank
            The stderr should be blank
          End

          It "rejects mismatched notify-keyspace-events readback ($1)"
            reply="notify-keyspace-events"$'\n'"$3"
            When call apply_parameter notify-keyspace-events "$2"
            The status should eq 1
            The stdout should be blank
            The stderr should eq "ERROR: CONFIG SET notify-keyspace-events readback mismatch"
            The stderr should satisfy short_diagnostic
          End
        End
      End

      Context "equivalent values"
        Parameters
          MaxMemory 2m $'MaxMemory\n2000000'
          MaxMemory 2m $'maxmemory\n2000000'
          Notify-Keyspace-Events Ex $'notify-keyspace-events\nxE'
          "client-output-buffer-limit normal" "2m 1m 60" $'client-output-buffer-limit\nnormal 2000000 1000000 60'
          "client-output-buffer-limit slave" "2m 1m 60" $'client-output-buffer-limit\nreplica 2000000 1000000 60'
        End

        It "accepts compatible key and value representations"
          reply="$3"
          When call apply_parameter "$1" "$2"
          The status should be success
          The stdout should eq "OK"
          The stderr should be blank
        End
      End

      Context "unequal values"
        Parameters
          notify-keyspace-events Ex "notify-keyspace-events" "GET"
          repl-backlog-size 1 $'repl-backlog-size\n16384'
          "client-output-buffer-limit normal" "2m 1m 6" $'client-output-buffer-limit\nnormal 2000000 1000000 60'
          "client-output-buffer-limit replica" "2m 1m 6" $'client-output-buffer-limit\nslave 2000000 1000000 60'
        End

        It "rejects different values or incomplete words"
          reply="$3"
          expected="ERROR: CONFIG SET $1 readback mismatch"
          if [ "${4:-}" = GET ]; then
            expected="ERROR: CONFIG GET $1 returned empty or unexpected key after SET"
          fi
          When call apply_parameter "$1" "$2"
          The status should eq 1
          The stdout should be blank
          The stderr should eq "$expected"
          The stderr should satisfy short_diagnostic
        End
      End

      It "redacts both values and the password on mismatch"
        export REDIS_DEFAULT_PASSWORD="private-password"
        init_reconfigure_env
        reply=$'masterauth\nprivate-readback'
        When call apply_parameter "masterauth" "private-request"
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET masterauth readback mismatch"
        The stderr should satisfy short_diagnostic
      End
    End

    Context "redis-cli diagnostics"
      redis-cli() {
        case "$(_redis_cli_operation "$@")" in
          SET) echo "SET warning" >&2; echo OK ;;
          GET) echo "GET warning" >&2; printf 'maxclients\n10003\n' ;;
        esac
      }

      It "keeps stderr separate from both replies"
        When call apply_parameter maxclients 10003
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "CONFIG SET fails"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "ERR unknown command"; return 1 ;;
          GET) printf 'maxclients\n10001\n'; return 0 ;;
        esac
      }

      It "returns failure when CONFIG SET returns error"
        When call apply_parameter "maxclients" "10003"
        The status should eq 112
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET maxclients rejected (ERR)"
        The stderr should satisfy short_diagnostic
      End
    End

    Context "readback mismatch"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            printf 'maxclients\n10001\n'
            return 0 ;;
        esac
      }

      It "returns failure when readback does not match"
        When call apply_parameter "maxclients" "10003"
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET maxclients readback mismatch"
        The stderr should satisfy short_diagnostic
        The stderr should not include "10001"
        The stderr should not include "10003"
      End
    End

    Context "readback returns nothing for non-empty value"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET) printf 'maxclients\n'; return 0 ;;
        esac
      }

      It "returns failure when CONFIG GET returns no value"
        When call apply_parameter "maxclients" "10003"
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG GET maxclients returned empty or unexpected key after SET"
        The stderr should satisfy short_diagnostic
      End
    End

    Context "redis-cli arguments and environment"
      redis-cli() {
        # Check the exported environment in a child process for both calls.
        /bin/sh -c '
          if [ -n "$REDIS_DEFAULT_PASSWORD" ]; then
            [ "$REDISCLI_AUTH" = "$REDIS_DEFAULT_PASSWORD" ]
          else
            [ "${REDISCLI_AUTH+set}" != set ]
          fi
        ' || return 1
        printf '%s\n' "$*" >> "$calls"
        case "$(_redis_cli_operation "$@")" in
          SET) echo "OK" ;;
          GET) printf 'maxclients\n10003\n' ;;
        esac
      }

      It "exports the complete password without passing -a or the password in argv"
        export REDIS_DEFAULT_PASSWORD='p w*$x'
        init_reconfigure_env
        When call apply_parameter "maxclients" "10003"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
        The contents of file "$calls" should eq $'--no-raw -p 6379 CONFIG SET maxclients 10003\n-p 6379 CONFIG GET maxclients'
      End

      Context "without a password"
        Parameters
          unset ""
          unset stale
          empty ""
          empty stale
        End

        It "removes inherited auth even if it is empty"
          if [ "$1" = empty ]; then export REDIS_DEFAULT_PASSWORD=""; fi
          export REDISCLI_AUTH="$2"
          init_reconfigure_env
          When call apply_parameter "maxclients" "10003"
          The status should be success
          The stdout should eq "OK"
          The stderr should be blank
          The contents of file "$calls" should eq $'--no-raw -p 6379 CONFIG SET maxclients 10003\n-p 6379 CONFIG GET maxclients'
        End
      End

      It "passes TLS flags to redis-cli"
        REDIS_CLI_TLS_CMD="--tls --cert /certs/tls.crt --key /certs/tls.key --cacert /certs/ca.crt"
        When call apply_parameter "maxclients" "10003"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
        The contents of file "$calls" should include "--no-raw $REDIS_CLI_TLS_CMD -p 6379 CONFIG SET"
        The contents of file "$calls" should include "$REDIS_CLI_TLS_CMD -p 6379 CONFIG GET"
      End

      It "uses the configured service port"
        service_port=6380
        When call apply_parameter "maxclients" "10003"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
        The contents of file "$calls" should eq $'--no-raw -p 6380 CONFIG SET maxclients 10003\n-p 6380 CONFIG GET maxclients'
      End
    End

    Context "subkey arguments and slave alias"
      redis-cli() {
        case "$(_redis_cli_operation "$@")" in
          SET)
            printf '%s|%s\n' "${@: -2:1}" "${@: -1}" > "$calls"
            echo "OK" ;;
          GET)
            printf 'client-output-buffer-limit\nnormal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60\n' ;;
        esac
      }

      It "splits subkey from key and prepends to value in CONFIG SET"
        When call apply_parameter "client-output-buffer-limit normal" "0 0 0"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
        The contents of file "$calls" should eq "client-output-buffer-limit|normal 0 0 0"
      End

      It "matches replica memory-unit value against slave bytes readback"
        When call apply_parameter "client-output-buffer-limit replica" "256mb 64mb 60"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
        The contents of file "$calls" should eq "client-output-buffer-limit|replica 256mb 64mb 60"
      End
    End

    Context "subkey replica with replica in readback (Redis 7+)"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            printf 'client-output-buffer-limit\nnormal 0 0 0 replica 268435456 67108864 60 pubsub 33554432 8388608 60\n'
            return 0
            ;;
        esac
      }

      It "matches replica memory-unit value against replica bytes readback"
        When call apply_parameter "client-output-buffer-limit replica" "256mb 64mb 60"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "subkey parameter with memory units (pubsub 32mb 8mb 60)"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            printf 'client-output-buffer-limit\nnormal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60\n'
            return 0
            ;;
        esac
      }

      It "matches pubsub memory-unit value against bytes readback"
        When call apply_parameter "client-output-buffer-limit pubsub" "32mb 8mb 60"
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "subkey parameter readback mismatch"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET)
            printf 'client-output-buffer-limit\nnormal 0 0 0 slave 268435456 67108864 60 pubsub 33554432 8388608 60\n'
            return 0
            ;;
        esac
      }

      It "fails when subkey value not found in readback"
        When call apply_parameter "client-output-buffer-limit normal" "999 999 999"
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG SET client-output-buffer-limit normal readback mismatch"
        The stderr should satisfy short_diagnostic
      End
    End

    Context "setting empty value"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET) printf 'notify-keyspace-events\n\n'; return 0 ;;
        esac
      }

      It "handles empty value CONFIG SET and readback"
        When call apply_parameter "notify-keyspace-events" ""
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End

      It "normalizes literal double-quote pair to empty string"
        When call apply_parameter "notify-keyspace-events" '""'
        The status should be success
        The stdout should eq "OK"
        The stderr should be blank
      End
    End

    Context "CONFIG GET fails"
      redis-cli() {
        local op
        op=$(_redis_cli_operation "$@")
        case "$op" in
          SET) echo "OK"; return 0 ;;
          GET) echo "private GET warning" >&2; echo "NOAUTH Authentication required."; return 1 ;;
        esac
      }

      It "returns failure when CONFIG GET returns error"
        When call apply_parameter "notify-keyspace-events" ""
        The status should eq 1
        The stdout should be blank
        The stderr should eq "ERROR: CONFIG GET notify-keyspace-events failed after SET (client exit 1)"
        The stderr should satisfy short_diagnostic
      End
    End
  End

  Describe "script entry point"
    setup_script() {
      setup_trace
      export calls
      export PATH="$trace_dir:$PATH"
      unset __SOURCED__
      script="$trace_dir/reconfigure.sh"
      sed "s|/scripts/|$trace_dir/|g" ../scripts/redis-reconfigure-config.sh > "$script"
      echo 'echo TLS >> "$calls"' > "$trace_dir/redis-cli-tls.sh"
      cat > "$trace_dir/redis-cli" <<'EOF'
#!/bin/sh
if [ "$1" = --no-raw ]; then shift; fi
if [ "$1" = --tls ]; then echo TLS-flag >> "$calls"; shift; fi
echo "$4" >> "$calls"
case "$4" in
  SET)
    if [ "$#" -eq 6 ] && [ -z "$6" ]; then echo OK; else echo "(error) ERR private"; fi ;;
  GET) printf '%s\n\n' "$5" ;;
esac
EOF
      chmod +x "$trace_dir/redis-cli"
    }
    Before "setup_script"
    After "cleanup_trace"

    Context "invalid arguments"
      Parameters
        "reconfigure requires a non-empty key and one value (got 0 args)"
        "online removal of maxclients is not supported" maxclients
        "online removal of masterauth is not supported" "masterauth 998877"
        "online removal of <invalid-key> is not supported" 'bad$key private'
        "reconfigure for maxclients requires 2 args (got 3)" maxclients 10003 extra
        "reconfigure requires a non-empty key and one value (got 2 args)" "" 10003
      End

      It "fails before loading TLS or calling redis-cli"
        expected="$1"
        shift
        When run /bin/sh "$script" "$@"
        The status should eq 112
        The stdout should be blank
        The stderr should eq "ERROR: $expected"
        The stderr should satisfy short_diagnostic
        The contents of file "$calls" should eq ""
      End
    End

    Context "TLS configuration"
      Context "unavailable TLS helper"
        Parameters
          missing
          failed
        End

        It "stops before redis-cli when TLS loading fails ($1)"
          if [ "$1" = missing ]; then
            rm "$trace_dir/redis-cli-tls.sh"
          else
            echo 'private_missing_command' > "$trace_dir/redis-cli-tls.sh"
          fi
          When run /bin/sh "$script" "masterauth 998877" "private"
          The status should eq 1
          The stdout should be blank
          The stderr should eq "ERROR: failed to load TLS configuration for masterauth"
          The stderr should satisfy short_diagnostic
          The contents of file "$calls" should eq ""
        End
      End

      unknown_exit() {
        (( unknown_exit < 112 || unknown_exit > 119 ))
      }

      It "suppresses fatal shell syntax errors without reporting a rejection"
        echo 'if private; then' > "$trace_dir/redis-cli-tls.sh"
        posix_sh=$(command -v dash || echo /bin/sh)
        When run "$posix_sh" "$script" masterauth private
        The status should be failure
        The status should satisfy unknown_exit
        The stdout should be blank
        The stderr should be blank
        The contents of file "$calls" should eq ""
      End

      Context "noisy TLS helper"
        noisy_tls() {
          echo 'echo private; echo private >&2; export REDIS_CLI_TLS_CMD=--tls' > "$trace_dir/redis-cli-tls.sh"
        }
        Before "noisy_tls"

        It "keeps TLS options and hides both streams on success"
          When run /bin/sh "$script" notify-keyspace-events ""
          The status should eq 0
          The stdout should eq OK
          The stderr should be blank
          The contents of file "$calls" should eq $'TLS-flag\nSET\nTLS-flag\nGET'
        End

        It "keeps TLS options and hides both streams on rejection"
          When run /bin/sh "$script" "save 900" private
          The status should eq 112
          The stdout should be blank
          The stderr should eq "ERROR: CONFIG SET save 900 rejected (ERR)"
          The stderr should satisfy short_diagnostic
          The contents of file "$calls" should eq $'TLS-flag\nSET'
        End
      End
    End

    It "passes an explicit empty value as the second argument"
      When run /bin/sh "$script" notify-keyspace-events ""
      The status should be success
      The stdout should eq "OK"
      The stderr should be blank
      The contents of file "$calls" should eq $'TLS\nSET\nGET'
    End
  End

  Describe "init_reconfigure_env()"
    cleanup_env() {
      unset SERVICE_PORT REDIS_DEFAULT_PASSWORD REDISCLI_AUTH
    }
    After "cleanup_env"

    Context "with defaults"
      setup() {
        unset SERVICE_PORT
        unset REDIS_DEFAULT_PASSWORD
      }
      Before "setup"

      It "sets default port and unsets auth"
        When call init_reconfigure_env
        The variable service_port should eq "6379"
        The status should be success
        The variable REDISCLI_AUTH should be undefined
      End
    End

    Context "with custom port and password"
      setup() {
        export SERVICE_PORT=6380
        export REDIS_DEFAULT_PASSWORD="mypass"
      }
      Before "setup"

      It "uses custom port and sets auth"
        When call init_reconfigure_env
        The variable service_port should eq "6380"
        The variable REDISCLI_AUTH should eq "mypass"
      End
    End
  End
End
