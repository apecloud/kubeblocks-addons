# shellcheck shell=sh

Describe "standalone-roleprobe.sh"
  setup() {
    # ShellSpec 0.28 resolves "run command" through PATH even for /bin/sh.
    saved_path=$PATH
    PATH="$PATH:/"
    TEST_DIR=$(mktemp -d)
    export MARIADB_STANDALONE_PROC_NET_DIR="$TEST_DIR"
    for table in tcp tcp6; do
      printf '  sl  local_address rem_address st\n' > "$TEST_DIR/$table"
    done
  }
  BeforeEach setup

  cleanup() {
    PATH=$saved_path
    rm -rf "${TEST_DIR:?}"
    unset MARIADB_STANDALONE_PROC_NET_DIR
  }
  AfterEach cleanup

  Context "with a local TCP 3306 listener"
    Parameters
      tcp  00000000                         00000000
      tcp6 00000000000000000000000000000000 00000000000000000000000000000000
      tcp  0100007F                         00000000
      tcp  0A01A8C0                         00000000
    End
    It "publishes primary for $1 address $2"
      printf '0: %s:0CEA %s:0000 0A\n' "$2" "$3" >> "$TEST_DIR/$1"

      When run command /bin/sh ../scripts/standalone-roleprobe.sh
      The status should be success
      The entire output should eq "primary"
    End
  End

  It "accepts an IPv4 listener when tcp6 is missing"
    rm "$TEST_DIR/tcp6"
    printf '0: 00000000:0CEA 00000000:0000 0A\n' >> "$TEST_DIR/tcp"

    When run command /bin/sh ../scripts/standalone-roleprobe.sh
    The status should be success
    The entire output should eq "primary"
  End

  It "ignores established connections and a remote port of 3306"
    printf '%s\n' '0: 0100007F:0CEA 0100007F:C001 01' \
                  '1: 0100007F:C001 0100007F:0CEA 0A' >> "$TEST_DIR/tcp"

    When run command /bin/sh ../scripts/standalone-roleprobe.sh
    The status should eq 1
    The output should eq ""
    The stderr should include "not listening on TCP 3306"
  End

  It "ignores listeners on kbagent ports 3501 and 3502"
    printf '%s\n' '0: 00000000:0DAD 00000000:0000 0A' \
                  '1: 00000000:0DAE 00000000:0000 0A' >> "$TEST_DIR/tcp"

    When run command /bin/sh ../scripts/standalone-roleprobe.sh
    The status should eq 1
    The output should eq ""
    The stderr should include "not listening on TCP 3306"
  End

  It "fails closed when both socket tables are missing"
    rm "$TEST_DIR/tcp" "$TEST_DIR/tcp6"

    When run command /bin/sh ../scripts/standalone-roleprobe.sh
    The status should eq 1
    The output should eq ""
    The stderr should include "not listening on TCP 3306"
  End
End
