# shellcheck shell=sh

Describe "reloader/update-parameter.sh"
  setup() {
    tmpdir=$(mktemp -d -t pg-reloader-XXXXXX)
    script=../reloader/update-parameter.sh
    bindir="$tmpdir/bin"
    mkdir -p "$bindir"
    PATH="$bindir:$PATH"
    CURL_LOG="$tmpdir/curl.log"
    : > "$CURL_LOG"
    export PATH CURL_LOG
    unset PATCH_EXIT PATCH_CODE POST_EXIT POST_CODE
    write_curl_stub
  }

  cleanup() {
    rm -rf "$tmpdir"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  # Record the exact call sequence and --data separately. Try to leak through
  # both descriptors even on success, when Patroni returns the full config.
  write_curl_stub() {
    cat > "$bindir/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 1 ]; do
  case "$1" in
    -X) method=$2; shift ;;
    --data) printf '%s' "$2" > "$CURL_LOG.data"; shift ;;
  esac
  shift
done
url=$1
[ ! -s "$CURL_LOG" ] || printf ' ' >> "$CURL_LOG"
printf '%s %s' "$method" "${url#http://localhost:8008}" >> "$CURL_LOG"
printf 'curl: raw-secret-leak\n' >&2
printf 'curl: fd3-secret\n' >&3 || :
case "$url" in
  */config)  code=${PATCH_CODE-200}; rc=${PATCH_EXIT:-0} ;;
  */reload)  code=${POST_CODE-202}; rc=${POST_EXIT:-0} ;;
  */restart) code=${POST_CODE-200}; rc=${POST_EXIT:-0} ;;
  *) exit 2 ;;
esac
printf '{"secret":"sentinel-secret"}\n%s' "$code"
exit "$rc"
EOF
    chmod +x "$bindir/curl"
  }

  # Check raw bytes before ShellSpec strips trailing newlines.
  run_update() {
    rc=0
    "${SHELLSPEC_SHELL:-/bin/sh}" "$@" > "$tmpdir/out" 2> "$tmpdir/err" || rc=$?
    if [ -s "$tmpdir/out" ]; then
      echo "unexpected stdout"
    fi
    if [ "$rc" -eq 0 ]; then
      [ ! -s "$tmpdir/err" ] || echo "unexpected stderr" >&2
    elif [ "$(wc -c < "$tmpdir/err")" -le 200 ] &&
         [ "$(wc -l < "$tmpdir/err")" -eq 1 ] &&
         LC_ALL=C grep -qx '[ -~]*' "$tmpdir/err"; then
      cat "$tmpdir/err" >&2
    else
      echo "invalid diagnostic format" >&2
    fi
    return "$rc"
  }

  curl_log() {
    cat "$CURL_LOG"
  }

  payload() {
    jq -cS . "$CURL_LOG.data"
  }

  Describe "parameter routing"
    Parameters
      reload  '{"loop_wait":null}' loop_wait
      reload  '{"postgresql":{"parameters":{"commit_delay":null}}}' commit_delay
      restart '{"postgresql":{"parameters":{"shared_buffers":null}}}' shared_buffers
      restart '{"postgresql":{"parameters":{"wal_log_hints":null}}}' wal_log_hints
      reload  '{"postgresql":{"parameters":{"work_mem":"64MB"}}}' work_mem 64MB
      reload  '{"loop_wait":"10"}' loop_wait 10
      reload  '{"postgresql":{"parameters":{"archive_command":""}}}' archive_command ""
      reload  '{"postgresql":{"parameters":{"search_path":"null"}}}' search_path null
      reload  '{"postgresql":{"parameters":{"archive_command":"/bin/true"}}}' archive_command "'/bin/true'"
      restart '{"postgresql":{"parameters":{"shared_buffers":"2GB"}}}' shared_buffers 2GB
      restart '{"postgresql":{"parameters":{"pg_stat_statements.max":"5000"}}}' pg_stat_statements.max 5000
      reload  '{"postgresql":{"parameters":{"auto_explain.log_min_duration":"100ms"}}}' auto_explain.log_min_duration 100ms
      reload  '{"postgresql":{"parameters":{"_ext.key-1":"on"}}}' _ext.key-1 on
    End

    It "sends $2 and calls /$1"
      endpoint=$1
      expected=$2
      shift 2
      When run run_update "$script" "$@"
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq "$expected"
      The result of function curl_log should eq "PATCH /config POST /$endpoint"
    End
  End

  It "preserves embedded quotes and backslashes"
    When run run_update "$script" archive_command 'cp '\''%p'\'' "a\new\target"'
    The status should eq 0
    The output should be blank
    The error should be blank
    The result of function payload should eq '{"postgresql":{"parameters":{"archive_command":"cp '\''%p'\'' \"a\\new\\target\""}}}'
    The result of function curl_log should eq "PATCH /config POST /reload"
  End

  Describe "argument validation"
    Parameters
      'missing parameter name'
      'missing parameter name' "" 64MB
      'invalid parameter name' 'work mem'
      'invalid parameter name' "$(printf 'work_mem\nsecret')"
      'invalid parameter name' "$(printf 'work_mem\tsecret')"
      'invalid parameter name' '-n'
      'invalid parameter name' '.bad'
      'invalid parameter name' '1bad'
      'invalid parameter name' 'work_mém'
      'invalid parameter name' 'password=secret123'
      'invalid parameter name' "$(printf 'a%0128d' 0)"
      'invalid parameter name' 'bad name' 64MB extra
      'work_mem: expected a parameter name and an optional value' work_mem 64MB extra-secret
      'work_mem: expected a parameter name and an optional value' work_mem "" ""
    End

    It "rejects invalid arguments before calling Patroni"
      expected=$1
      shift
      When run run_update "$script" "$@"
      The status should eq 112
      The output should be blank
      The error should eq "$expected"
      The result of function curl_log should be blank
    End
  End

  Describe "PATCH failures"
    Parameters
      400 112 'rejected with HTTP 400'
      403 112 'rejected with HTTP 403'
      404 112 'rejected with HTTP 404'
      422 112 'rejected with HTTP 422'
      408 1 'failed with HTTP 408'
      409 1 'failed with HTTP 409'
      429 1 'failed with HTTP 429'
      500 1 'failed with HTTP 500'
      503 1 'failed with HTTP 503'
      302 1 'failed with HTTP 302'
      000 1 'failed with HTTP 000'
      sentinel-secret 1 'returned invalid status'
      2xx 1 'returned invalid status'
      4000 1 'returned invalid status'
    End

    It "classifies HTTP $1 without calling reload or restart"
      export PATCH_CODE="$1"
      When run run_update "$script" work_mem value-secret
      The status should eq "$2"
      The output should be blank
      The error should eq "work_mem: Patroni PATCH /config $3"
      The result of function curl_log should eq "PATCH /config"
    End
  End

  Describe "PATCH connection failures"
    Parameters:value 7 28 112
    It "treats curl exit $1 as unknown even if the status looks like a rejection"
      export PATCH_EXIT="$1" PATCH_CODE=400
      When run run_update "$script" work_mem value-secret
      The status should eq 1
      The output should be blank
      The error should eq "work_mem: cannot reach Patroni API: PATCH /config"
      The result of function curl_log should eq "PATCH /config"
    End
  End

  Describe "failures after a successful PATCH"
    Parameters
      work_mem reload 400 0 'Patroni POST /reload failed with HTTP 400'
      work_mem reload 503 0 'Patroni POST /reload failed with HTTP 503'
      work_mem reload sentinel-secret 0 'POST /reload returned invalid status'
      work_mem reload 000 7 'cannot reach Patroni: POST /reload'
      shared_buffers restart 400 0 'Patroni POST /restart failed with HTTP 400'
      shared_buffers restart 409 0 'Patroni POST /restart failed with HTTP 409'
      shared_buffers restart 503 0 'Patroni POST /restart failed with HTTP 503'
      shared_buffers restart 2xx 0 'POST /restart returned invalid status'
      shared_buffers restart 000 28 'cannot reach Patroni: POST /restart'
    End

    It "reports a committed PATCH for /$2 HTTP $3 and curl exit $4"
      export POST_CODE="$3" POST_EXIT="$4"
      When run run_update "$script" "$1" value-secret
      The status should eq 1
      The output should be blank
      The error should eq "$1: PATCH /config committed; $5"
      The result of function curl_log should eq "PATCH /config POST /$2"
    End
  End

  It "keeps a 128-byte name in the longest restart diagnostic"
    name=$(printf 'a%0127d' 0)
    cp "$script" ../reloader/patroni-parameter.yaml "$tmpdir/"
    printf '%s' "- \"$name\"" > "$tmpdir/restart-parameter.yaml"
    export POST_CODE=503
    When run run_update "$tmpdir/update-parameter.sh" "$name"
    The status should eq 1
    The output should be blank
    The error should eq "$name: PATCH /config committed; Patroni POST /restart failed with HTTP 503"
    The result of function curl_log should eq "PATCH /config POST /restart"
  End

  Describe "metadata failures"
    Parameters
      restart patroni missing
      patroni restart missing
      restart patroni empty
      patroni restart empty
    End

    It "fails safely with a $3 $1 list"
      cp "$script" "../reloader/$2-parameter.yaml" "$tmpdir/"
      if [ "$3" = empty ]; then
        : > "$tmpdir/$1-parameter.yaml"
      fi
      When run run_update "$tmpdir/update-parameter.sh" work_mem value-secret
      The status should eq 1
      The output should be blank
      The error should eq "work_mem: failed to load parameter metadata"
      The result of function curl_log should be blank
    End
  End

  Describe "encoding failures"
    Parameters:value 0 1 112
    It "rejects empty output or a failed jq (exit $1) without leaking diagnostics"
      export JQ_EXIT="$1"
      cat > "$bindir/jq" <<'EOF'
#!/bin/sh
printf 'jq: raw-secret-leak\n' >&2
printf 'jq: fd3-secret\n' >&3 || :
exit "$JQ_EXIT"
EOF
      chmod +x "$bindir/jq"
      When run run_update "$script" work_mem value-secret
      The status should eq 1
      The output should be blank
      The error should eq "work_mem: failed to encode parameter payload"
      The result of function curl_log should be blank
    End
  End

  Describe "unexpected shell errors"
    Parameters:value unset exit
    It "maps an unexpected $1 to a sanitized unknown outcome"
      inject_fault='
        __SOURCED__=1
        . "$0"
        in_array() {
          if [ "$fault" = unset ]; then
            unset secret
            : "$secret"
          fi
          exit 112
        }
        fault=$1
        update_parameter work_mem value-secret
      '
      When run run_update -c "$inject_fault" "$script" "$1"
      The status should eq 1
      The output should be blank
      The error should eq "work_mem: unexpected internal error during parameter update"
      The result of function curl_log should be blank
    End
  End
End
