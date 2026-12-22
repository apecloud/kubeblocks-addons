# shellcheck shell=sh

Describe "reloader/update-parameter.sh"

  script_path() {
    printf "%s" "../reloader/update-parameter.sh"
  }

  setup() {
    tmpdir=$(mktemp -d -t pg-reloader-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CURL_LOG="${tmpdir}/curl.log"
    : > "${CURL_LOG}"
    export PATH CURL_LOG
    unset CURL_EXIT PATCH_BODY PATCH_CODE RELOAD_BODY RELOAD_CODE RESTART_BODY RESTART_CODE 2>/dev/null || true
    export PATCH_BODY='{"secret":"sentinel-secret"}'
    export RELOAD_BODY="$PATCH_BODY" RESTART_BODY="$PATCH_BODY"
    write_curl_stub
  }

  cleanup() {
    rm -rf "${tmpdir}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  # The stub emulates `curl -s -m 30 -w "\n%{http_code}" ...`: it prints the
  # canned response body, a newline, then the canned HTTP status code, and
  # records every invocation so tests can assert which endpoints were called.
  write_curl_stub() {
    cat > "${bindir}/curl" <<'EOF'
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
if [ -n "${CURL_EXIT:-}" ]; then
  exit "${CURL_EXIT}"
fi
case "$url" in
  */config)  printf '%s\n%s' "${PATCH_BODY:-}"   "${PATCH_CODE:-200}" ;;
  */reload)  printf '%s\n%s' "${RELOAD_BODY:-}"  "${RELOAD_CODE:-202}" ;;
  */restart) printf '%s\n%s' "${RESTART_BODY:-}" "${RESTART_CODE:-200}" ;;
  *)         printf '%s\n%s' "" "404" ;;
esac
EOF
    chmod +x "${bindir}/curl"
  }

  curl_log() {
    cat "$CURL_LOG"
  }

  payload() {
    jq -cS . "$CURL_LOG.data"
  }

  Describe "parameter routing"
    It "removes a Patroni parameter"
      When run sh "$(script_path)" loop_wait
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"loop_wait":null}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "removes a PostgreSQL override"
      When run sh "$(script_path)" commit_delay
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"commit_delay":null}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "restarts after removing a restart-class override"
      When run sh "$(script_path)" shared_buffers
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"shared_buffers":null}}}'
      The result of function curl_log should eq "PATCH /config POST /restart"
    End

    It "sets a PostgreSQL string"
      When run sh "$(script_path)" work_mem '64MB'
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"work_mem":"64MB"}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "keeps numeric Patroni values as strings"
      When run sh "$(script_path)" loop_wait '10'
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"loop_wait":"10"}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "preserves an empty string"
      When run sh "$(script_path)" archive_command ''
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"archive_command":""}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "keeps literal null as a string"
      When run sh "$(script_path)" search_path 'null'
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"search_path":"null"}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "strips one outer quote pair"
      When run sh "$(script_path)" archive_command "'/bin/true'"
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"archive_command":"/bin/true"}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "preserves embedded quotes and backslashes"
      When run sh "$(script_path)" archive_command 'cp '\''%p'\'' "a\new\target"'
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"archive_command":"cp '\''%p'\'' \"a\\new\\target\""}}}'
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "restarts after setting a restart-class parameter"
      When run sh "$(script_path)" shared_buffers '2GB'
      The status should eq 0
      The output should be blank
      The error should be blank
      The result of function payload should eq '{"postgresql":{"parameters":{"shared_buffers":"2GB"}}}'
      The result of function curl_log should eq "PATCH /config POST /restart"
    End
  End

  Describe "patroni API error propagation"
    It "fails on PATCH /config HTTP 400 without leaking the response"
      export PATCH_CODE=400
      When run sh "$(script_path)" work_mem 64MB
      The status should be failure
      The output should be blank
      The error should include "PATCH /config failed with HTTP 400"
      The error should not include "sentinel-secret"
      The result of function curl_log should eq "PATCH /config"
    End

    It "fails on PATCH /config HTTP 503 without leaking the response"
      export PATCH_CODE=503
      When run sh "$(script_path)" work_mem 64MB
      The status should be failure
      The output should be blank
      The error should include "PATCH /config failed with HTTP 503"
      The error should not include "sentinel-secret"
      The result of function curl_log should eq "PATCH /config"
    End

    It "fails on a connection failure without leaking the response"
      export CURL_EXIT=7
      When run sh "$(script_path)" work_mem 64MB
      The status should be failure
      The output should be blank
      The error should include "cannot reach patroni API: PATCH /config"
      The error should not include "sentinel-secret"
      The result of function curl_log should eq "PATCH /config"
    End

    It "fails on POST /reload HTTP 503 without leaking the response"
      export RELOAD_CODE=503
      When run sh "$(script_path)" work_mem 64MB
      The status should be failure
      The output should be blank
      The error should include "POST /reload failed with HTTP 503"
      The error should not include "sentinel-secret"
      The result of function curl_log should eq "PATCH /config POST /reload"
    End

    It "fails on POST /restart HTTP 503 without leaking the response"
      export RESTART_CODE=503
      When run sh "$(script_path)" shared_buffers 2GB
      The status should be failure
      The output should be blank
      The error should include "POST /restart failed with HTTP 503"
      The error should not include "sentinel-secret"
      The result of function curl_log should eq "PATCH /config POST /restart"
    End
  End

  Describe "argument validation"
    It "rejects no arguments before calling Patroni"
      When run sh "$(script_path)"
      The status should be failure
      The error should include "missing param name"
      The result of function curl_log should be blank
    End

    It "rejects an empty name before calling Patroni"
      When run sh "$(script_path)" "" 64MB
      The status should be failure
      The error should include "missing param name"
      The result of function curl_log should be blank
    End

    It "rejects extra arguments before calling Patroni"
      When run sh "$(script_path)" work_mem 64MB unexpected
      The status should be failure
      The error should eq "expected a parameter name and an optional value"
      The result of function curl_log should be blank
    End

    It "rejects extra empty arguments before calling Patroni"
      When run sh "$(script_path)" work_mem "" ""
      The status should be failure
      The error should eq "expected a parameter name and an optional value"
      The result of function curl_log should be blank
    End
  End
End
