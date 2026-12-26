# shellcheck shell=bash

Describe "update-parameter.sh"
  setup_tools() {
    tools=$(mktemp -d)
    ln -s "$(command -v tr)" "$tools/tr"
    ln -s /bin/sh "$tools/sh"
    HTTP_PORT=19669
    export HTTP_PORT
  }

  cleanup_tools() {
    rm -rf "$tools"
  }

  Before "setup_tools"
  After "cleanup_tools"

  update_flag() {
    PATH="$tools" no_proxy=127.0.0.1 /bin/sh ../scripts/update-parameter.sh --max_allowed_query_size 8388608
  }

  Context "with curl"
    setup_curl() {
      ln -s "$(command -v python3)" "$tools/python3"
      cat > "$tools/curl" <<'CURL'
#!/bin/sh
printf '%s\n' "$@" > "$0.args"
printf '%s\n' "$response"
exit "$curl_status"
CURL
      chmod +x "$tools/curl"
    }

    run_curl() {
      response=$1 curl_status=${2:-0} update_flag
    }

    Before "setup_curl"

    It "prefers curl and sends the flag without its leading dashes"
      When call run_curl $'{\n  "errCode": 0\n}'
      The status should be success
      The output should include '"errCode": 0'
      The contents of file "$tools/curl.args" should include $'-X\nPUT\n'
      The contents of file "$tools/curl.args" should include $'-m\n10\n'
      The contents of file "$tools/curl.args" should include $'-d\n{"max_allowed_query_size":"8388608"}\n'
      The contents of file "$tools/curl.args" should end with "http://127.0.0.1:$HTTP_PORT/flags"
    End

    It "reports failed options on stderr"
      When call run_curl '{"failedOptions":["x"]}'
      The status should eq 1
      The output should include "failedOptions"
      The stderr should include "failed to update"
    End

    It "rejects a bad request response"
      When call run_curl '{"errorMessage":"Bad request"}'
      The status should eq 1
      The output should include "Bad request"
      The stderr should include "Bad request"
    End

    It "propagates curl connection failures"
      When call run_curl "" 7
      The status should eq 7
    End
  End

  Context "with python3 only"
    start_server() {
      ln -s "$(command -v python3)" "$tools/python3"
      python3 -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import sys

class FlagsHandler(BaseHTTPRequestHandler):
    def do_PUT(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path != "/flags" or body != b"""{"max_allowed_query_size":"8388608"}""":
            self.send_error(422)
            return
        status, response = Path(sys.argv[1]).read_text().split("\n", 1)
        self.send_response(int(status))
        self.end_headers()
        self.wfile.write(response.encode())

with HTTPServer(("127.0.0.1", 0), FlagsHandler) as server:
    print(server.server_port, flush=True)
    server.timeout = 15
    server.handle_request()
' "$tools/response" </dev/null >"$tools/port" 2>"$tools/server.log" &
      server_pid=$!
      for ((i=0; i<100; i++)); do
        if [ -s "$tools/port" ] && read -r HTTP_PORT < "$tools/port"; then return 0; fi
        sleep 0.05
      done
      stop_server
      cat "$tools/server.log" >&2
      return 1
    }

    stop_server() {
      if [ -n "${server_pid:-}" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
        server_pid=
      fi
    }

    run_python() {
      printf '%s\n%s' "$1" "$2" > "$tools/response"
      update_flag
    }

    Before "start_server"
    After "stop_server"

    It "updates the flag using urllib"
      When call run_python 200 '{"errCode":0}'
      The status should be success
      The output should eq '{"errCode":0}'
    End

    It "rejects failed options"
      When call run_python 200 '{"failedOptions":["x"]}'
      The status should eq 1
      The output should include "failedOptions"
      The stderr should include "failedOptions"
    End

    It "reports the HTTP 400 response body on stderr"
      When call run_python 400 '{"errorMessage":"Bad request"}'
      The status should eq 1
      The output should include "Bad request"
      The stderr should include "Bad request"
    End

    It "fails when the server refuses connections"
      stop_server
      When call update_flag
      The status should be failure
      The stderr should include "Connection refused"
    End
  End

  It "reports missing HTTP clients"
    When call update_flag
    The status should eq 127
    The stderr should include "neither curl nor python3"
  End

  It "requires HTTP_PORT"
    unset HTTP_PORT
    When call update_flag
    The status should be failure
    The stderr should include "HTTP_PORT is not set"
  End
End
