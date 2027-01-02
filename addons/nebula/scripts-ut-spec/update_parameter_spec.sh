# shellcheck shell=bash

Describe "update-parameter.sh"
  setup_tools() {
    tools=$(mktemp -d)
    ln -s "$(command -v tr)" "$tools/tr"
    ln -s "$(command -v sed)" "$tools/sed"
    echo 'output = /dev/null' > "$tools/.curlrc"
    export HTTP_PORT=19669
    export marker=PRIVATE_MARKER
  }

  stop_server() {
    if [ -n "${server_pid:-}" ]; then
      kill "$server_pid" 2>/dev/null || true
      wait "$server_pid" 2>/dev/null || true
      server_pid=
    fi
  }

  cleanup_tools() {
    stop_server
    rm -rf "$tools"
  }

  Before "setup_tools"
  After "cleanup_tools"

  update_flag() (
    unset no_proxy NO_PROXY
    proxy=http://127.0.0.1:1
    PATH="$tools" CURL_HOME="$tools" http_proxy="$proxy" HTTP_PROXY="$proxy" \
      all_proxy="$proxy" ALL_PROXY="$proxy" /bin/sh ../scripts/update-parameter.sh "$@"
  )

  Context "with a local flags endpoint"
    start_server() {
      python3 -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json, os, re, signal, sys, time

root = Path(sys.argv[1])
marker = os.environ["marker"]

class FlagsHandler(BaseHTTPRequestHandler):
    def parse_request(self):
        if not super().parse_request():
            return False
        with (root / "requests").open("a") as log:
            print(self.command, self.path, file=log)
        return True

    def do_PUT(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path != "/flags" or self.headers.get_content_type() != "application/json":
            self.send_error(400)
            return
        mode, value, response = (root / "response").read_text(encoding="utf-8").split("\n", 2)
        if json.loads(body) != {"max_allowed_query_size": value}:
            self.send_error(422)
            return
        if mode == "timeout":
            time.sleep(15)
            return
        if mode == "disconnect":
            return
        status = int(mode)
        self.send_response(status)
        if status in (302, 307):
            self.send_header("Location", "/" + marker)
        self.end_headers()
        # Inject raw bytes, including NUL and malformed UTF-8, after decoding the fixture.
        raw = re.sub(rb"<([0-9A-F]{2})>", lambda m: bytes([int(m[1], 16)]), response.encode())
        self.wfile.write(raw)

with HTTPServer(("127.0.0.1", 0), FlagsHandler) as server:
    print(server.server_port, flush=True)
    signal.alarm(25)  # Bound the server lifetime if the test runner exits early.
    server.serve_forever()
' "$tools" </dev/null >"$tools/port" 2>"$tools/server.log" &
      server_pid=$!
      for ((i=0; i<100; i++)); do
        if [ -s "$tools/port" ] && read -r HTTP_PORT < "$tools/port"; then return 0; fi
        sleep 0.05
      done
      cat "$tools/server.log" >&2
      return 1
    }

    Before "start_server"

    request() {
      ln -s "$(command -v "$1")" "$tools/$1"
      printf '%s\n%s\n%s' "$2" "$3" "${4:-}" > "$tools/response"
      update_flag --max_allowed_query_size "$3"
    }

    Context "successful updates"
      Parameters:matrix
        curl python3
        "8388608" "" 'PRIVATE_MARKER "quoted" \ $ 中文'
      End

      It "sends the original string as JSON with $1"
        When call request "$1" 200 "$2" $'{\n  "errCode": 0\n}'
        The status should be success
        The output should be blank
        The stderr should be blank
        The contents of file "$tools/requests" should eq "PUT /flags"
      End
    End

    Context "HTTP status and response classification"
      Parameters:dynamic
        for client in curl python3; do
          for code in 400 404 405 422; do
            %data "$client" "$code" '{"errCode":0}' 112 "request rejected, HTTP $code"
          done
          for code in 302 307 500 502; do
            %data "$client" "$code" '{"errCode":0}' 1 "unexpected HTTP $code"
          done
          %data "$client" 204 "" 1 "unconfirmed response, HTTP 204"
          for body in \
            '{"failedOptions":["PRIVATE_MARKER"]}' \
            '{"errCode":-1,"a":"<x>","A":"%e","%e":true}' \
            '{"errCode":-1,"message":"参数无效"}' \
            '{"errCode":1,"message":"\uD83D\uDE80"}' \
            '{"errCode":1,"message":"é🚀\uD7FF\uE000"}' \
            '{"errCode":-1}' \
            '{"errCode":1,"errorMessage":"PRIVATE_MARKER"}' \
            '{"errCode":1,"message":"a\nb","retry":false}' \
            '{"message":"a\"b","failedOptions":["x","y"]}'; do
            %data "$client" 200 "$body" 112 "request rejected, HTTP 200"
          done
          for body in \
            "" 'PRIVATE_MARKER' '{}' '{K:Z}' '{%k:%z}' \
            '{"errCode":0}<00>' '{"errCode":-1,"msg":"a<00>b"}' \
            '{"errCode":-1,"message":"<E4><B8>"}' '{"failedOptions":["<FF>"]}' \
            '{"errCode":-1,"message":"<E4>A<B8><AD>"}' \
            '{"errCode":-1,"message":"<E4><C2><80><B8><AD>"}' \
            '{"errCode":-1,"message":"<C0><80>"}' \
            '{"errCode":-1,"message":"<ED><A0><80>"}' \
            '{"errCode":-1,"message":"<F4><90><80><80>"}' \
            '{"errCode":1,"message":"\uD800"}' '{"errCode":1,"message":"\uDC00"}' \
            '{"fAiledOptions":["x"]}' '{"errCode":1,"message":"\uXXXX"}' \
            '{"errCode":1,"message":"first","message":"other"}' \
            '{"errCode":' '{"errCode": 0' '{"failedOptions":["x"' \
            '{"errCode": 0 0}' '{"errCode": "1"}' '{"errCode": 01}' \
            '{"errCode":+1}' '{"errCode":-0}' '{"errCode":1.5}' \
            '{"errCode":true}' '{"errCode":null}' '{"errCode":0,"extra":1}' \
            '{"failedOptions":[]}' '{"failedOptions":"x"}' '{"failedOptions":[1]}' \
            '{"errCode":0,"failedOptions":["x"]}' \
            '{"failedOptions":["x"],"failedOptions":["y"]}' \
            '{"errCode":1,"errCode":2}' \
            '{"errCode":1,"message":"a\nb","failedOptions":[],"source":"server"}' \
            '{"errCode":1,"message":"a\nb","errCode":0,"source":"server"}' \
            '{"errCode":1,"err\u0043ode":0}' '{"err\u0043ode":0}' \
            '{"errCode":1,"details":{"msg":"x"}}' \
            '{"errCode":1,"message":"\q"}' $'{"errCode":1,"message":"a\nb"}'; do
            %data "$client" 200 "$body" 1 "unconfirmed response, HTTP 200"
          done
        done
      End

      It "classifies HTTP $2 with $1 and body $3 without redirecting or leaking data"
        When call request "$1" "$2" "$marker" "$3"
        The status should eq "$4"
        The output should be blank
        The stderr should eq "failed to update max_allowed_query_size: $5"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
        The contents of file "$tools/requests" should eq "PUT /flags"
      End
    End

    Context "transport failures"
      Parameters
        curl refused "curl exit code 7"
        python3 refused URLError
        curl disconnect "curl exit code 52"
        python3 disconnect RemoteDisconnected
        python3 timeout "[Tt]imeout*"
      End

      It "reports only the error category for $1 on $2"
        if [ "$2" = refused ]; then stop_server; fi
        When call request "$1" "$2" "$marker"
        The status should eq 1
        The output should be blank
        The stderr should match pattern "failed to update max_allowed_query_size: $3"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
      End
    End

    Context "invalid input"
      Parameters
        usage
        usage ""
        usage "" PRIVATE_MARKER
        usage k PRIVATE_MARKER extra
        removal k
        removal PRIVATE_MARKER
        name -- PRIVATE_MARKER
        name --bad-name PRIVATE_MARKER
        name ----dup PRIVATE_MARKER
        name --PRIVATE_MARKER-bad x
        control k $'PRIVATE_MARKER\nmore'
        control k $'PRIVATE_MARKER\n'
        control k $'PRIVATE_MARKER\t'
        control k $'PRIVATE_MARKER\r'
        control k $'PRIVATE_MARKER\x7f'
      End

      It "rejects $1 before sending any request"
        case "$1" in
          usage) reason="usage: update-parameter.sh NAME VALUE; online parameter removal is not supported" ;;
          removal) reason="online parameter removal is not supported" ;;
          name) reason="invalid parameter name" ;;
          control) reason="failed to update k: value contains control characters" ;;
        esac
        ln -s "$(command -v curl)" "$tools/curl"
        When call update_flag "${@:2}"
        The status should eq 112
        The output should be blank
        The stderr should eq "$reason"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
        The path "$tools/requests" should not be exist
      End
    End
  End

  stub_client() {
    cat > "$tools/$1" <<'CLIENT'
#!/bin/sh
echo called > "$0.called"
echo "$marker Traceback" >&2
printf '%s' "$client_output"
exit "$client_status"
CLIENT
    chmod +x "$tools/$1"
    export client_status="$2" client_output="$3"
  }

  Context "invalid HTTP_PORT"
    Parameters:matrix
      curl python3
      unset "" 0 01234 19669PRIVATE_MARKER 65536 100000 999999999999999999999999
    End

    It "rejects port '$2' before invoking $1"
      stub_client "$1" 0 '{"errCode":0}200'
      HTTP_PORT="$2"
      if [ "$2" = unset ]; then unset HTTP_PORT; fi
      reason="invalid HTTP_PORT"
      if [ -z "${HTTP_PORT:-}" ]; then reason="HTTP_PORT is not set"; fi
      When call update_flag k "$marker"
      The status should eq 112
      The output should be blank
      The stderr should eq "failed to update k: $reason"
      The stderr should not include "$marker"
      The stderr should not include "Traceback"
      The path "$tools/$1.called" should not be exist
    End
  End

  Context "client failures"
    Parameters
      curl 22 "curl exit code 22"
      curl 28 "curl exit code 28"
      curl 112 "curl exit code 112"
      python3 2 "python3 execution failed"
      python3 112 "python3 execution failed"
      python3 1 "python3 execution failed" "ERR:bad type PRIVATE_MARKER"
    End

    It "normalizes $1 exit $2 to 1 and suppresses native diagnostics"
      if [ "$1" = curl ]; then stub_client python3 0 '{"errCode":0}200'; fi
      stub_client "$1" "$2" "${4:-$marker}"
      When call update_flag k "$marker"
      The status should eq 1
      The output should be blank
      The stderr should eq "failed to update k: $3"
      The stderr should not include "$marker"
      The stderr should not include "Traceback"
    End
  End

  Context "invalid HTTP status"
    Parameters:matrix
      curl python3
      20 "" PRIVATE_MARKER 2x0 000
    End

    It "rejects missing or malformed status from $1"
      stub_client "$1" 0 "$2"
      When call update_flag k "$marker"
      The status should eq 1
      The output should be blank
      The stderr should eq "failed to update k: unconfirmed HTTP status"
      The stderr should not include "$marker"
      The stderr should not include "Traceback"
    End
  End

  It "reports missing HTTP clients"
    When call update_flag k "$marker"
    The status should eq 112
    The output should be blank
    The stderr should eq "neither curl nor python3 is available to update k"
    The stderr should not include "$marker"
    The stderr should not include "Traceback"
  End
End
