# shellcheck shell=bash

Describe "update-parameter.sh"
  setup_tools() {
    tools=$(mktemp -d)
    ln -s "$(command -v tr)" "$tools/tr"
    ln -s "$(command -v sed)" "$tools/sed"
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

  update_flag() {
    PATH="$tools" no_proxy=127.0.0.1 NO_PROXY=127.0.0.1 /bin/sh ../scripts/update-parameter.sh "$@"
  }

  Context "with a local flags endpoint"
    start_server() {
      python3 -c '
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json, os, signal, sys, time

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
        mode, value = (root / "response").read_text(encoding="utf-8").split("\n", 1)
        if json.loads(body) != {"max_allowed_query_size": value}:
            self.send_error(422)
            return
        if mode == "timeout":
            time.sleep(15)
            return
        if mode == "disconnect":
            return
        if mode == "failedOptions":
            status, response = 200, json.dumps({"failedOptions": [marker]})
        elif mode == "200":
            status, response = 200, "{\n  \"errCode\": 0\n}"
        else:
            status, response = int(mode), "{\"errCode\":0}" if mode != "204" else ""
        self.send_response(status)
        if status in (302, 307):
            self.send_header("Location", "/" + marker)
        self.end_headers()
        self.wfile.write(response.encode())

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
      printf '%s\n%s' "$2" "$3" > "$tools/response"
      update_flag --max_allowed_query_size "$3"
    }

    Context "successful updates"
      Parameters:matrix
        curl python3
        "8388608" "" 'PRIVATE_MARKER "quoted" \ $ 中文'
      End

      It "sends the original string as JSON with $1"
        When call request "$1" 200 "$2"
        The status should be success
        The output should be blank
        The stderr should be blank
        The contents of file "$tools/requests" should eq "PUT /flags"
      End
    End

    Context "rejected updates"
      Parameters:matrix
        curl python3
        failedOptions 204 302 307 400 500
      End

      It "rejects $2 with $1 without following redirects or revealing data"
        code=${2/failedOptions/200}
        When call request "$1" "$2" "$marker"
        The status should eq 1
        The output should be blank
        The stderr should eq "failed to update max_allowed_query_size: request rejected, HTTP $code"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
        The contents of file "$tools/requests" should eq "PUT /flags"
      End
    End

    Context "transport failures"
      Parameters
        curl refused 7 "curl exit code 7"
        python3 refused 1 URLError
        curl disconnect 52 "curl exit code 52"
        python3 disconnect 1 RemoteDisconnected
        python3 timeout 1 "[Tt]imeout*"
      End

      It "reports only the error category for $1 on $2"
        if [ "$2" = refused ]; then stop_server; fi
        When call request "$1" "$2" "$marker"
        The status should eq "$3"
        The output should be blank
        The stderr should match pattern "failed to update max_allowed_query_size: $4"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
      End
    End

    Context "invalid input"
      Parameters
        "online parameter removal"
        "online parameter removal" k
        "online parameter removal" "" PRIVATE_MARKER
        "online parameter removal" k PRIVATE_MARKER extra
        "invalid parameter name" -- PRIVATE_MARKER
        "invalid parameter name" --PRIVATE_MARKER-bad x
        "invalid parameter name" ----PRIVATE_MARKER x
        "control characters" k $'PRIVATE_MARKER\nmore'
        "control characters" k $'PRIVATE_MARKER\n'
        "control characters" k $'PRIVATE_MARKER\t'
        "control characters" k $'PRIVATE_MARKER\x7f'
      End

      It "rejects $1 before sending any request"
        ln -s "$(command -v curl)" "$tools/curl"
        When call update_flag "${@:2}"
        The status should eq 1
        The output should be blank
        The stderr should include "$1"
        The stderr should not include "$marker"
        The stderr should not include "Traceback"
        The path "$tools/requests" should not be exist
      End
    End
  End

  Context "when both clients are present"
    Parameters:value 22 28

    It "prefers curl, propagates exit $1 and suppresses native diagnostics"
      ln -s "$(command -v python3)" "$tools/python3"
      cat > "$tools/curl" <<'CURL'
#!/bin/sh
echo "$marker" >&2
exit "$curl_status"
CURL
      chmod +x "$tools/curl"
      export curl_status="$1"
      When call update_flag k "$marker"
      The status should eq "$1"
      The output should be blank
      The stderr should eq "failed to update k: curl exit code $1"
      The stderr should not include "$marker"
      The stderr should not include "Traceback"
    End
  End

  It "reports missing HTTP clients"
    When call update_flag k "$marker"
    The status should eq 127
    The output should be blank
    The stderr should eq "neither curl nor python3 is available to update k"
    The stderr should not include "$marker"
    The stderr should not include "Traceback"
  End

  It "requires HTTP_PORT"
    unset HTTP_PORT
    When call update_flag k "$marker"
    The status should be failure
    The output should be blank
    The stderr should include "HTTP_PORT is not set"
    The stderr should not include "$marker"
    The stderr should not include "Traceback"
  End
End
