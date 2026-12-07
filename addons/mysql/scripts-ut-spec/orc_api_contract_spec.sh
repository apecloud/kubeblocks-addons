# shellcheck shell=bash

Describe 'Orchestrator API contract'
  setup() {
    fixture=$(mktemp -d)
    export PATH="$fixture:$PATH" CALLS="$fixture/calls" ORCHESTRATOR_API=http://orc/api
    : > "$CALLS"
    printf '#!/bin/sh\nexit 0\n' > "$fixture/sleep"
    chmod +x "$fixture/sleep"
    if [[ $(uname) == Darwin ]]; then ln -s "$(command -v sed)" "$fixture/gsed"; fi
  }
  BeforeEach 'setup'
  AfterEach 'rm -rf "$fixture"'

  Describe 'initial alias registration'
    setup_init() {
      export POD_NAME=mysql-0 CLUSTER_NAME=business WRITE_RC=0
      sed 's|/scripts/orchestrator-client|client|g' ../scripts/init-mysql-instance-for-orc.sh > "$fixture/init"
      cat > "$fixture/client" <<'CLIENT'
#!/bin/bash
echo "$*" >> "$CALLS"
case "$2" in
  discover) exit 0 ;;
  which-cluster-master) echo mysql-0:3306 ;;
  set-cluster-alias) exit "$WRITE_RC" ;;
  which-cluster-alias)
    # The alias becomes visible only on the second read.
    [[ $(grep -c which-cluster-alias "$CALLS") == 2 ]] && echo business ;;
  *) exit 99 ;;
esac
CLIENT
      printf '#!/bin/sh\necho direct-curl >> "$CALLS"\nexit 99\n' > "$fixture/curl"
      chmod +x "$fixture/client" "$fixture/curl"
    }
    BeforeEach 'setup_init'

    register() {
      # mysql and logging are incidental to the registration contract.
      bash -c 'source "$1"; mysql() { cat >/dev/null; }; mysql_log() { echo "$*"; }; register_cluster_in_orchestrator; exit 0' _ "$fixture/init"
    }

    It 'writes the alias once through the chart client and polls only the readback'
      When run register
      The status should be success
      The stdout should include 'Cluster alias set successfully'
      The contents of file "$CALLS" should equal $'-c discover -i mysql-0\n-c which-cluster-master -i mysql-0\n-c set-cluster-alias -i mysql-0 -alias business\n-c which-cluster-alias -i mysql-0\n-c which-cluster-alias -i mysql-0'
    End

    It 'propagates a rejected write through the caller without retrying it'
      WRITE_RC=1
      When run register
      The status should be failure
      The stderr should include 'Failed to set cluster alias'
      The stdout should not include 'Cluster alias set successfully'
      The contents of file "$CALLS" should equal $'-c discover -i mysql-0\n-c which-cluster-master -i mysql-0\n-c set-cluster-alias -i mysql-0 -alias business'
    End
  End

  Describe 'packaged clients'
    setup_curl() {
      cat > "$fixture/curl" <<'CURL'
#!/bin/bash
[[ " $* " == *' --head '* ]] && exit 0
echo "${!#}" >> "$CALLS"
if [[ "$CURL_RC" == 22 && " $* " != *' --fail-with-body '* ]]; then
  [[ " $* " != *' -fsS '* ]] || exit 22
  printf '%s' "$BODY"
  exit 0
fi
printf '%s' "$BODY"
exit "$CURL_RC"
CURL
      chmod +x "$fixture/curl"
    }
    BeforeEach 'setup_curl'

    It 'returns the server error body to raw API callers on HTTP rejection'
      export CURL_RC=22 BODY='{"Code":"ERROR","Message":"denied"}'
      check_raw_response() {
        local client rc
        for client in ../scripts/orchestrator-client.sh ../orc-tools/orchestrator-client.sh; do
          : > "$CALLS"
          rc=0
          bash "$client" -c api -path clusters-info > "$fixture/out" || rc=$?
          [[ $rc == 1 && "$(cat "$fixture/out")" == "$BODY" &&
              "$(cat "$CALLS")" == 'http://orc/api/clusters-info' ]] || return 1
        done
      }
      When call check_raw_response
      The status should be success
    End

    Describe 'response handling'
      Parameters
        0 '{"Code":"OK"}' 0 ''
        0 '{"Code":"ERROR","Message":"denied"}' 1 'denied'
        22 '{"Code":"ERROR","Message":"denied"}' 1 'denied'
        22 '{"Code":"OK"}' 1 'HTTP'
        22 'unavailable' 1 'HTTP'
        0 '' 1 'Invalid'
        0 'null' 1 'Invalid'
        0 '{' 1 'Invalid'
      End
      It 'handles each completed response once in both clients'
        export CURL_RC=$1 BODY=$2
        check_clients() {
          local client rc
          for client in ../scripts/orchestrator-client.sh ../orc-tools/orchestrator-client.sh; do
            : > "$CALLS"
            rc=0
            bash "$client" -c forget-cluster -alias business > "$fixture/out" 2> "$fixture/err" || rc=$?
            echo "$client: rc=$rc calls=$(wc -l < "$CALLS" | tr -d ' ')"
            [[ "$(cat "$CALLS")" == 'http://orc/api/forget-cluster/business' && "$rc" == "$1" ]] || return 1
            [[ -z "$2" ]] || grep -Fq "$2" "$fixture/err" || return 1
          done
        }
        When call check_clients "$3" "$4"
        The status should be success
        The output should include '../orc-tools/orchestrator-client.sh:'
      End
    End
  End
End
