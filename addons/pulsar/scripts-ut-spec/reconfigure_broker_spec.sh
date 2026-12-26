# shellcheck shell=sh

Describe 'Pulsar broker reconfiguration'
  Include ../scripts/reconfigure-broker.sh

  setup_admin() {
    export TMPDIR="$SHELLSPEC_TMPBASE/reconfigure"
    export PULSAR_HOME="$TMPDIR/home" PULSAR_MOUNTED_CLIENT_CONF="$TMPDIR/mounted"
    export PULSAR_BROKER_MAJOR=4 ADMIN_RC=0 ADMIN_MESSAGE=''
    base="$PULSAR_HOME/conf/client.conf"
    admin="$PULSAR_HOME/bin/pulsar-admin"
    op=update-dynamic-config
    key=allowAutoTopicCreation
    mkdir -p "$PULSAR_HOME/bin" "$PULSAR_HOME/conf"
    printf 'webServiceUrl=http://localhost:8080/\nauthParams=\nkeep=a=b\n' > "$base"
    cat > "$admin" <<'MOCK'
#!/bin/sh
printf '%s\n' "$@" > "$TMPDIR/args"
printf '%s\n' "$PULSAR_CLIENT_CONF" > "$TMPDIR/path"
if [ "$PULSAR_CLIENT_CONF" != "$PULSAR_HOME/conf/client.conf" ]; then
  LC_ALL=C ls -l "$PULSAR_CLIENT_CONF" > "$TMPDIR/mode"
  cat "$PULSAR_CLIENT_CONF" > "$TMPDIR/merged"
fi
if [ -n "$ADMIN_MESSAGE" ]; then
  printf '%s\n' 'secret-value https://token:secret@broker:8443' "$ADMIN_MESSAGE"
  printf '%s\n' 'response-body token:secret-jwt' ' at java.lang.Thread.run(Thread.java:1)' >&2
  (printf 'secret on inherited descriptor\n' >&3) 2>/dev/null || :
fi
exit "$ADMIN_RC"
MOCK
    chmod +x "$admin"
  }

  cleanup_admin() {
    rm -rf "$SHELLSPEC_TMPBASE/reconfigure"
  }
  BeforeEach 'setup_admin'
  AfterEach 'cleanup_admin'

  # Compare bytes, including the final newline, so extra lines or raw output fail.
  expect_result() {
    expected_rc=$1
    expected_diag=$2
    shift 2
    actual_rc=0
    reconfigure_broker "$@" > "$TMPDIR/out" 2> "$TMPDIR/err" || actual_rc=$?
    if [ "$actual_rc" != "$expected_rc" ]; then
      echo "expected exit $expected_rc, got $actual_rc" >&2
      return 1
    fi
    [ ! -s "$TMPDIR/out" ] || return 1
    if [ -n "$expected_diag" ]; then
      [ "$(wc -c < "$TMPDIR/err")" -le 200 ] || return 1
      printf '%s\n' "$expected_diag" | cmp - "$TMPDIR/err" || return 1
    else
      [ ! -s "$TMPDIR/err" ] || return 1
    fi
    [ ! -f "$TMPDIR/path" ] || [ "$(cat "$TMPDIR/path")" = "$base" ] ||
      [ ! -e "$(cat "$TMPDIR/path")" ]
  }

  expect_local_failure() {
    expect_result "$@" && [ ! -e "$TMPDIR/args" ]
  }

  check_update() {
    ADMIN_MESSAGE='HTTP 412 ignored on success'
    expect_result 0 '' "$1" "$2" || return 1
    printf '%s\n' brokers "$op" --config "$1" --value "$2" | cmp - "$TMPDIR/args"
  }

  Context 'updates on all majors'
    Parameters:value 2 3 4
    It "preserves the exact value on Pulsar $1"
      PULSAR_BROKER_MAJOR=$1
      check_values() {
        check_update dispatchThrottlingRateInMsg 5000 &&
          check_update brokerInterceptors '' &&
          check_update backlogQuotaDefaultLimitGB -1 &&
          check_update _a.b-9 "a  b 'c' \"d\" \\e"
      }
      When call check_values
      The status should be success
    End
  End

  Context 'deletions without in-memory reset'
    Parameters:value 2 3
    It "rejects removal before invoking Pulsar $1"
      PULSAR_BROKER_MAJOR=$1
      When call expect_local_failure 112 "$key: dynamic config removal is unsupported on Pulsar $1.x" "$key"
      The status should be success
    End
  End

  It 'deletes an override on Pulsar 4'
    When call expect_result 0 '' "$key"
    The status should be success
    The contents of file "$TMPDIR/args" should equal "$(printf '%s\n' brokers delete-dynamic-config --config "$key")"
  End

  It 'handles missing and empty names and rejects extra arguments'
    check_arity() {
      expect_local_failure 112 'missing parameter name' &&
        expect_local_failure 112 'missing parameter name' '' secret-value &&
        expect_local_failure 112 "$key: expected a parameter name and an optional value" "$key" true secret-token
    }
    When call check_arity
    The status should be success
  End

  It 'never echoes an unsafe name'
    check_names() {
      for name in 'bad name' "$(printf 'a\nb')" "$(printf 'a\001b')" "$(printf 'a\377b')" \
        -x .x 0x x=y 中文 "$(printf '%0129d' 0 | tr 0 x)"; do
        expect_local_failure 112 'invalid parameter name' "$name" secret-value || return 1
      done
    }
    When call check_names
    The status should be success
  End

  It 'keeps a maximum-length key and the transport error within 200 bytes'
    key=$(printf '%0128d' 0 | tr 0 x)
    ADMIN_RC=1 ADMIN_MESSAGE=ConnectException
    When call expect_result 1 "$key: cannot reach Pulsar admin endpoint during $op" "$key" secret-value
    The status should be success
  End

  Context 'invalid version configuration'
    Parameters:value missing unsupported
    It "rejects a $1 major"
      if [ "$1" = missing ]; then unset PULSAR_BROKER_MAJOR; else PULSAR_BROKER_MAJOR=5; fi
      When call expect_local_failure 1 "$key: invalid Pulsar broker version configuration" "$key"
      The status should be success
    End
  End

  It 'sanitizes an unexpected exit before validation'
    is_safe_param_name() { exit 42; }
    When call expect_local_failure 1 'unexpected internal error during parameter update' 'bad name'
    The status should be success
  End

  It 'cleans up and preserves the safe key on an unexpected exit after the call'
    classify_failure() { exit 42; }
    ADMIN_RC=1
    printf 'authParams=secret' > "$PULSAR_MOUNTED_CLIENT_CONF"
    When call expect_result 1 "$key: unexpected internal error during parameter update" "$key" true
    The status should be success
    The file "$TMPDIR/merged" should be exist
  End

  It 'does not overwrite or remove a pre-existing temporary file'
    collision="$TMPDIR/kb-pulsar-client.$$.conf"
    printf 'existing' > "$collision"
    touch "$PULSAR_MOUNTED_CLIENT_CONF"
    When call expect_local_failure 1 "$key: Pulsar client.conf unavailable" "$key" true
    The status should be success
    The contents of file "$collision" should equal 'existing'
  End

  Context 'local environment'
    Parameters:value missing_home missing_admin not_executable missing_base bad_mount bad_tmpdir
    It "fails closed on $1"
      reason='pulsar-admin executable unavailable'
      case "$1" in
        missing_home) PULSAR_HOME="$TMPDIR/missing" ;;
        missing_admin) rm "$admin" ;;
        not_executable) chmod -x "$admin" ;;
        *) reason='Pulsar client.conf unavailable' ;;
      esac
      case "$1" in
        missing_base) rm "$base" ;;
        bad_mount) mkdir "$PULSAR_MOUNTED_CLIENT_CONF" ;;
        bad_tmpdir) touch "$PULSAR_MOUNTED_CLIENT_CONF"; mkdir "$TMPDIR/kb-pulsar-client.$$.conf" ;;
      esac
      When call expect_local_failure 1 "$key: $reason" "$key" secret-value
      The status should be success
    End
  End

  Context 'direct use of the image client configuration'
    Parameters:value absent same_file symlink
    It "uses the base file when the mount is $1"
      case "$1" in
        same_file) PULSAR_MOUNTED_CLIENT_CONF=$base ;;
        symlink) ln -s "$base" "$PULSAR_MOUNTED_CLIENT_CONF" ;;
      esac
      When call expect_result 0 '' "$key" true
      The status should be success
      The contents of file "$TMPDIR/path" should equal "$base"
    End
  End

  Context 'merged client configuration'
    Parameters
      0 '' ''
      112 'HTTP 412' 'rejected with HTTP 412'
      1 'HTTP 503' 'failed with HTTP 503'
    End
    It "merges overrides privately and removes the file on exit $1"
      printf 'authPlugin=plugin\r\nauthParams=token:secret-jwt\r\nwebServiceUrl=https://localhost:8443/' > "$PULSAR_MOUNTED_CLIENT_CONF"
      ADMIN_RC=$1 ADMIN_MESSAGE=$2
      diag=''
      if [ "$1" != 0 ]; then diag="$key: pulsar-admin $op $3"; fi
      When call expect_result "$1" "$diag" "$key" secret-value
      The status should be success
      The contents of file "$TMPDIR/mode" should start with '-rw-------'
      The contents of file "$TMPDIR/merged" should equal "$(printf '%s\n' keep=a=b authPlugin=plugin authParams=token:secret-jwt webServiceUrl=https://localhost:8443/)"
    End
  End

  It 'retains the default endpoint with a partial mount'
    printf 'chunkingEnabled=false\r\ncompressionType=NONE' > "$PULSAR_MOUNTED_CLIENT_CONF"
    When call expect_result 0 '' "$key" true
    The status should be success
    The contents of file "$TMPDIR/merged" should include 'webServiceUrl=http://localhost:8080/'
    The contents of file "$TMPDIR/merged" should include 'compressionType=NONE'
  End

  Context 'structured HTTP codes'
    Parameters
      'HTTP ' 400
      'HTTP/1.0 ' 401
      'HTTP/1.1 ' 403
      'HTTP/2 ' 404
      'Status code: ' 412
      'status code: ' 422
    End
    It "recognizes $1$2 after invalid status fragments"
      ADMIN_RC=1 ADMIN_MESSAGE="$(printf 'HTTP 4129\n%s000 %s%s %s4120' "$1" "$1" "$2" "$1")"
      When call expect_result 112 "$key: pulsar-admin $op rejected with HTTP $2" "$key" secret-value
      The status should be success
    End
  End

  Context 'uncertain HTTP results'
    Parameters:value 408 409 429 500 502 503 504
    It "gives HTTP $1 priority over rejection text on delete"
      ADMIN_RC=1 ADMIN_MESSAGE="HTTP $1 Invalid dynamic-config value"
      When call expect_result 1 "$key: pulsar-admin delete-dynamic-config failed with HTTP $1" "$key"
      The status should be success
    End
  End

  Context 'explicit rejection without a status'
    Parameters
      "Can't update non-dynamic configuration" 'non-dynamic parameter'
      'not a dynamic configuration' 'non-dynamic parameter'
      "isn't dynamic" 'non-dynamic parameter'
      'Invalid dynamic-config value' 'invalid value'
      'PulsarAdminException$PreconditionFailedException' 'with HTTP 412'
      'PulsarAdminException$BadRequestException' 'with HTTP 400'
      'PulsarAdminException$NotFoundException' 'with HTTP 404'
      'PulsarAdminException$NotAuthorizedException' '(unauthorized)'
      'Unauthorized to validateBothSuperuserAndBrokerOperation' '(unauthorized)'
      'This operation requires super-user access' '(unauthorized)'
      'Authentication required' '(unauthorized)'
      'Authorization is not enabled' '(unauthorized)'
      "Don't have permission" '(unauthorized)'
    End
    It "classifies $1"
      ADMIN_RC=1 ADMIN_MESSAGE=$1
      When call expect_result 112 "$key: pulsar-admin $op rejected $2" "$key" secret-value
      The status should be success
    End
  End

  Context 'transport failures'
    Parameters:value 'Error connecting to: https://token:secret@broker:8443' ConnectException 'Connection refused' 'Connection reset' TimeoutException 'timed out' 'Request Timeout' UnknownHostException 'No route to host' 'Network is unreachable' SSLException SSLHandshakeException 'PKIX path' OpenSslEngine
    It "prioritizes $1 over a rejection"
      ADMIN_RC=1 ADMIN_MESSAGE="$1 HTTP 412"
      When call expect_result 1 "$key: cannot reach Pulsar admin endpoint during $op" "$key" secret-value
      The status should be success
    End
  End

  Context 'uncertain outcomes'
    Parameters
      1 'java.lang.ClassNotFoundException: org.example.AuthPlugin'
      1 'java.io.FileNotFoundException: /etc/certs/ca.pem'
      1 'NoClassDefFoundError HTTP 404'
      1 'NoSuchFileException HTTP 404'
      1 'UnsupportedAuthPluginException HTTP 401'
      1 '2026-12-23 10:00:00,412 ERROR KeeperException'
      1 'broker:412 MetadataStoreException'
      1 'HTTP 4120 NotFoundException'
      1 'HTTP 200'
      1 ''
      112 'unknown JVM error'
    End
    It "does not infer a rejection from $2"
      ADMIN_RC=$1 ADMIN_MESSAGE=$2
      When call expect_result 1 "$key: pulsar-admin $op failed (outcome unknown)" "$key" secret-value
      The status should be success
    End
  End

  Context 'client exit status takes precedence'
    Parameters
      126 'pulsar-admin executable unavailable'
      127 'pulsar-admin executable unavailable'
      143 'pulsar-admin update-dynamic-config interrupted by signal'
    End
    It "handles exit $1"
      ADMIN_RC=$1 ADMIN_MESSAGE='HTTP 412'
      When call expect_result 1 "$key: $2" "$key" secret-value
      The status should be success
    End
  End
End
