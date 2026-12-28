# shellcheck shell=sh
# Execution-level test of accountProvision SQL escaping for standalone.
# It extracts the shared command from _helpers.tpl (that block is plain
# shell with no Go-template interpolation, so raw extraction is faithful), runs
# it with a mocked `mariadb` that captures the final statement passed via -e,
# and asserts the account value lands inside a properly-closed single-quoted
# literal for adversarial inputs. Because it executes the shipped script, a
# drift in the template's escaping would fail this test.

Describe "standalone accountProvision SQL escaping (shipped implementation)"
  setup() {
    AP_DIR="$(mktemp -d)"
    HELPERS_TPL="${SHELLSPEC_CWD:?}/addons/mariadb/templates/_helpers.tpl"
    # Extract the accountProvision command block (plain shell, no templating).
    python3 - "${HELPERS_TPL}" > "${AP_DIR}/account-provision.sh" <<'PYEOF'
import sys, re
lines = open(sys.argv[1]).read().splitlines()
out, in_ap, in_block, bi = [], False, False, None
for ln in lines:
    if re.match(r'\s*accountProvision:\s*$', ln):
        in_ap = True; continue
    if in_ap and re.match(r'\s*roleProbe:\s*$', ln):
        break
    if in_ap and re.match(r'\s*- \|\s*$', ln):
        in_block = True; continue
    if in_block:
        if ln.strip() == "":
            out.append(""); continue
        ind = len(ln) - len(ln.lstrip())
        if bi is None: bi = ind
        if ind < bi and ln.strip(): break
        out.append(ln[bi:])
sys.stdout.write("\n".join(out) + "\n")
PYEOF
    # Mock mariadb: capture the statement passed to -e into a file.
    cat > "${AP_DIR}/mariadb" <<MOCK
#!/bin/sh
while [ \$# -gt 0 ]; do
  if [ "\$1" = "-e" ]; then shift; printf '%s' "\$1" > "${AP_DIR}/statement"; fi
  shift
done
MOCK
    chmod +x "${AP_DIR}/mariadb"
  }
  BeforeEach setup
  cleanup() { rm -rf "${AP_DIR}"; }
  AfterEach cleanup

  run_provision() {
    KB_ACCOUNT_NAME="$1"
    KB_ACCOUNT_PASSWORD="$2"
    KB_ACCOUNT_STATEMENT="CREATE USER '\${KB_ACCOUNT_NAME}'@'%' IDENTIFIED BY '\${KB_ACCOUNT_PASSWORD}'; GRANT ALL ON \${ALL_DB} TO '\${KB_ACCOUNT_NAME}'@'%';"
    MARIADB_ROOT_USER="root"
    MARIADB_ROOT_PASSWORD="rootpw"
    export KB_ACCOUNT_NAME KB_ACCOUNT_PASSWORD KB_ACCOUNT_STATEMENT MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD
    PATH="${AP_DIR}:${PATH}" sh "${AP_DIR}/account-provision.sh"
    cat "${AP_DIR}/statement"
  }

  It "doubles a single quote in the password so it stays inside the literal"
    When call run_provision "app" "p'x"
    The output should include "IDENTIFIED BY 'p''x'"
    The output should not include "IDENTIFIED BY 'p'x'"
  End

  It "neutralizes a SQL injection payload in the password"
    When call run_provision "app" "p'; DROP TABLE x; --"
    The output should include "IDENTIFIED BY 'p''; DROP TABLE x; --'"
  End

  It "doubles a trailing backslash so it cannot escape the closing quote"
    When call run_provision "app" 'pa\'
    The output should include "IDENTIFIED BY 'pa\\\\'"
  End

  It "preserves ampersand and pipe verbatim inside the literal"
    When call run_provision "app" 'a|b&c'
    The output should include "IDENTIFIED BY 'a|b&c'"
  End

  It "doubles a single quote in the account name"
    When call run_provision "ev'il" "pw"
    The output should include "CREATE USER 'ev''il'@'%'"
  End
End

Describe "galera-account-provision.sh"
  setup_rotation() {
    AP_DIR=$(mktemp -d)
    export AP_DIR KB_ACCOUNT_NAME=kb_sst KB_ACCOUNT_STATEMENT=update
    export MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=testroot KB_ACCOUNT_PASSWORD=testsst
    export SST_RUN_DIR="$AP_DIR/sst-run"
    export GALERA_ACCOUNT_PROVISION_CLI="$AP_DIR/mariadb"
    export PROBE_RESULT=mariabackup PROBE_RC=0
    expected_probe="--protocol=tcp -h127.0.0.1 -P3306 -uroot -N -s -e SET SESSION wsrep_on=OFF; SELECT @@GLOBAL.wsrep_sst_method;"
    cat > "$AP_DIR/timeout" <<'MOCK'
#!/bin/sh
shift
exec "$@"
MOCK
    cat > "$AP_DIR/mariadb" <<'MOCK'
#!/bin/sh
printf '%s\n' "$*" >> "$AP_DIR/calls"
[ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] || exit 2
case "$*" in
  *" -e "*)
    printf '%b\n' "$PROBE_RESULT"
    exit "$PROBE_RC"
    ;;
  *) cat > "$AP_DIR/sql" ;;
esac
MOCK
    chmod +x "$AP_DIR/timeout" "$AP_DIR/mariadb"
  }
  BeforeEach setup_rotation
  cleanup_rotation() { command rm -r "$AP_DIR"; }
  AfterEach cleanup_rotation

  rotate() {
    PATH="$AP_DIR:$PATH" /bin/sh "$SHELLSPEC_CWD/addons/mariadb/scripts/galera-account-provision.sh"
  }

  It "defers rotation without connecting during startup reconciliation"
    mkdir -p "$SST_RUN_DIR"
    touch "$SST_RUN_DIR/.sst-user-reconciling"
    When call rotate
    The status should equal 1
    The stderr should include "deferring rotation"
    The path "$AP_DIR/calls" should not be exist
  End

  It "resumes probing and rotation after the startup marker is removed"
    mkdir -p "$SST_RUN_DIR"
    touch "$SST_RUN_DIR/.sst-user-reconciling"
    rm "$SST_RUN_DIR/.sst-user-reconciling"
    When call rotate
    The status should be success
    The contents of file "$AP_DIR/calls" should include "$expected_probe"
    The contents of file "$AP_DIR/sql" should include "SET GLOBAL wsrep_sst_auth"
  End

  Context "SST methods"
    Parameters:value mariabackup rsync
    It "probes first and rotates locally in one batch for $1 without passwords in argv"
      PROBE_RESULT="$1"
      expected_calls="$expected_probe
--protocol=tcp --skip-print-query-on-error -h127.0.0.1 -P3306 -uroot"
      expected_sql="SET SESSION wsrep_on=OFF;
SET SESSION sql_log_bin=0;
SET SESSION sql_log_off=1;
SET SESSION slow_query_log=0;
CREATE USER IF NOT EXISTS 'kb_sst'@'localhost' IDENTIFIED BY 'testsst';
ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY 'testsst';
ALTER USER 'kb_sst'@'localhost' ACCOUNT UNLOCK;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';
FLUSH PRIVILEGES;"
      if [ "$1" = mariabackup ]; then
        expected_sql="$expected_sql
SET GLOBAL wsrep_sst_auth = 'kb_sst:testsst';"
      fi
      When call rotate
      The status should be success
      The contents of file "$AP_DIR/calls" should equal "$expected_calls"
      The contents of file "$AP_DIR/sql" should equal "$expected_sql"
    End
  End

  Context "probe errors"
    Parameters
      "failed" 1 "mariabackup"
      "empty" 0 ""
      "multiple words" 0 "rsync mariabackup"
      "multiple lines" 0 'rsync\nmariabackup'
    End
    It "does not write after a bad probe ($1)"
      PROBE_RC="$2"
      PROBE_RESULT="$3"
      When call rotate
      The status should be failure
      The stderr should include "wsrep_sst_method"
      The contents of file "$AP_DIR/calls" should equal "$expected_probe"
      The path "$AP_DIR/sql" should not be exist
    End
  End

  Context "unsupported requests"
    Parameters
      root update
      app update
      kb_sst create
      kb_sst 'SELECT 1'
    End
    It "rejects account $1 or statement $2 before connecting"
      KB_ACCOUNT_NAME="$1"
      KB_ACCOUNT_STATEMENT="$2"
      When call rotate
      The status should be failure
      The stderr should include "unsupported account"
      The path "$AP_DIR/calls" should not be exist
    End
  End

  Context "required credentials"
    Parameters:value MARIADB_ROOT_USER MARIADB_ROOT_PASSWORD KB_ACCOUNT_PASSWORD
    It "rejects missing $1 before connecting"
      unset "$1"
      When call rotate
      The status should be failure
      The stderr should include "missing required"
      The path "$AP_DIR/calls" should not be exist
    End
  End

  Context "password characters"
    Parameters
      space 'a b'
      tab 'a\tb'
      LF 'a\nb'
      CR 'a\rb'
      control 'a\001b'
      hash 'a#b'
      semicolon 'a;b'
      backslash 'a\\b'
      trailing-backslash 'a\\'
      single-quote "a'b"
      double-quote 'a"b'
      backtick 'a`b'
    End
    It "rejects $1 in the password before connecting"
      KB_ACCOUNT_PASSWORD=$(printf '%b' "$2")
      When call rotate
      The status should be failure
      The stderr should include "invalid kb_sst password"
      The path "$AP_DIR/calls" should not be exist
    End
  End
End
