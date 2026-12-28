# shellcheck shell=bash

Describe "Galera state snapshot transfer"
  Include ../scripts/galera-start.sh

  setup() {
    TEST_DIR=$(mktemp -d)
    export TEST_DIR DATA_DIR="${TEST_DIR}/data" SST_RUN_DIR="${TEST_DIR}/run"
    export GALERA_CONF_FILE="${TEST_DIR}/my.cnf"
    export GALERA_CGROUP_V2_MEM_MAX="${TEST_DIR}/memory.max"
    export GALERA_CGROUP_V1_MEM_LIMIT="${TEST_DIR}/memory.limit_in_bytes"
    export MARIADB_SST_USER=kb_sst MARIADB_SST_PASSWORD=testonly
    export MARIADB_ROOT_USER=root MARIADB_ROOT_PASSWORD=testroot POD_NAME=galera-0
    export SST_INIT_SQL="${SST_RUN_DIR}/init-sst-user.sql"
    SST_CNF="${SST_RUN_DIR}/sst.cnf"
    SST_MARKER="$SST_RUN_DIR/.sst-user-reconciling"
    unset GALERA_SST_USE_MEMORY GALERA_SST_BACKUP_THREADS
    mkdir -p "$DATA_DIR"
    touch "$GALERA_CONF_FILE"
  }
  cleanup() { command rm -rf "$TEST_DIR"; }
  BeforeEach setup
  AfterEach cleanup

  # Keep the tests independent of the host's MariaDB, user and cgroup layout.
  id() { echo 999; }
  chown() { printf '%s\n' "$*" >> "$TEST_DIR/owners"; }
  my_print_defaults() {
    [ "$1" = "--defaults-file=$GALERA_CONF_FILE" ] || return 1
    shift
    [ "$*" != "${FAIL_GROUPS:-}" ] || return 1
    local group
    for group in "$@"; do
      if [ -f "$TEST_DIR/$group" ]; then cat "$TEST_DIR/$group"; fi
    done
  }

  Describe "effective method"
    Context "server option groups"
      Parameters:value mysqld server mariadb mariadbd galera
      It "reads the method and respects backup-threads from [$1]"
        printf '%s\n' --wsrep_sst_method=mariabackup --backup_threads=3 > "$TEST_DIR/$1"
        GALERA_SST_BACKUP_THREADS=2
        read_overrides() {
          resolve_effective_sst_method && generate_sst_cnf
        }
        When call read_overrides
        The status should be success
        The output should equal "mariabackup"
        The contents of file "$SST_CNF" should not include "backup-threads"
      End
    End

    It "keeps rsync when my.cnf is missing"
      command rm "$GALERA_CONF_FILE"
      FAIL_GROUPS="mysqld server mariadb mariadbd galera"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "rsync"
    End

    It "fails when an existing my.cnf cannot be parsed"
      FAIL_GROUPS="mysqld server mariadb mariadbd galera"
      When call resolve_effective_sst_method
      The status should be failure
      The output should equal ""
    End

    Parameters
      "--port=3306" "--max-connections=10" "rsync"
      "--wsrep_sst_method=mariabackup" "--port=3306" "mariabackup"
      "--wsrep-sst-method=mariabackup" "--loose_wsrep_sst_method=rsync" "rsync"
      "--wsrep_sst_method=rsync" "--loose-wsrep-sst-method=mariabackup" "mariabackup"
    End
    It "takes the last normalized method from mysqld and mariadb ($2)"
      echo "$1" > "$TEST_DIR/mysqld"
      echo "$2" > "$TEST_DIR/mariadb"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "$3"
    End
  End

  Describe "prepare memory"
    It "preserves an explicit size"
      GALERA_SST_USE_MEMORY=1g
      When call compute_sst_use_memory
      The status should be success
      The output should equal "1g"
    End

    Parameters
      "268435456" "-" "64M"
      "536870912" "-" "72M"
      "1073741824" "-" "152M"
      "4294967296" "-" "512M"
      "max" "-" "128M"
      "max" "536870912" "72M"
      "-" "9223372036854771712" "128M"
      "bad" "1125899906842624" "128M"
      "0" "18446744073709551615" "128M"
      "-" "-" "128M"
    End
    It "uses a finite cgroup limit, 8M alignment and bounds (v2=$1 v1=$2)"
      if [ "$1" != "-" ]; then echo "$1" > "$GALERA_CGROUP_V2_MEM_MAX"; fi
      if [ "$2" != "-" ]; then echo "$2" > "$GALERA_CGROUP_V1_MEM_LIMIT"; fi
      When call compute_sst_use_memory
      The status should be success
      The output should equal "$3"
    End
  End

  Describe "memory-backed SST files"
    It "protects all 19 upstream and flat datadir paths"
      expected='cpat = .*\.pem$\|.*galera\.cache$\|.*sst_in_progress$\|.*\.sst$\|.*gvwstate\.dat$\|.*grastate\.dat$\|.*\.err$\|.*\.log$\|.*RPM_UPGRADE_MARKER$\|.*RPM_UPGRADE_HISTORY$\|.*/\.galera-role$\|.*/\.galera-role\.tmp$\|.*/\.galera-synced$\|.*/\.galera-shutting-down$\|.*/\.galera-bootstrap-pending$\|.*/lost\+found$\|.*/log$\|.*/binlog$\|.*/tmp$'
      When call generate_sst_cnf
      The status should be success
      The contents of file "$SST_CNF" should include "[mysqld]"
      The contents of file "$SST_CNF" should include "wsrep_sst_auth = kb_sst:testonly"
      The contents of file "$SST_CNF" should include "[sst]"
      The contents of file "$SST_CNF" should include "$expected"
      The contents of file "$SST_CNF" should include "use-memory = 128M"
      The contents of file "$SST_CNF" should not include "backup-threads"
    End

    It "sets ownership and modes for the mysql entrypoint and its EXIT trap"
      id() { echo 0; }
      permissions() {
        prepare_sst_initdb_sql && generate_sst_cnf || return 1
        ls -ld "$SST_RUN_DIR" | cut -c1-10
        ls -l "$SST_CNF" "$SST_INIT_SQL" | cut -c1-10
      }
      When call permissions
      The status should be success
      The output should equal "drwx--x--x
-rw-------
-rw-------"
      The contents of file "$TEST_DIR/owners" should include "mysql:mysql $SST_RUN_DIR"
      The contents of file "$TEST_DIR/owners" should include "mysql:mysql $SST_CNF"
      The contents of file "$TEST_DIR/owners" should include "mysql:mysql $SST_INIT_SQL"
    End

    It "fails if root cannot hand off a file"
      id() { echo 0; }
      chown() { [ "$2" = "$SST_RUN_DIR" ]; }
      When call generate_sst_cnf
      The status should be failure
    End

    It "applies tuning only for options without a user override"
      GALERA_SST_BACKUP_THREADS=2
      GALERA_SST_USE_MEMORY=256M
      echo "--cpat=custom" > "$TEST_DIR/sst"
      When call generate_sst_cnf
      The status should be success
      The contents of file "$SST_CNF" should not include "cpat"
      The contents of file "$SST_CNF" should include "use-memory = 256M"
      The contents of file "$SST_CNF" should include "backup-threads = 2"
    End

    It "does not accept a dangling credential symlink after a failed cleanup"
      mkdir -p "$SST_RUN_DIR"
      ln -s "$TEST_DIR/missing" "$SST_CNF"
      rm() { return 0; }
      When call remove_stale_memory_sst_cnf
      The status should be failure
    End

    It "fails closed if the old memory file cannot be deleted"
      mkdir -p "$SST_RUN_DIR"
      touch "$SST_CNF"
      rm() { return 1; }
      When call remove_stale_memory_sst_cnf
      The status should be failure
      The path "$SST_CNF" should be exist
    End

    Context "operator overrides"
      Parameters
        "sst" "mysqld"
        "xtrabackup" "server"
        "mariabackup" "mariadb"
        "sst" "sst"
        "xtrabackup" "mariabackup"
        "mariabackup" "xtrabackup"
      End
      It "honors explicit cpat, use-memory in [$1] and backup-threads in [$2]"
        GALERA_SST_BACKUP_THREADS=2
        echo "--cpat=custom" > "$TEST_DIR/sst"
        echo "--loose_use_memory=96M" >> "$TEST_DIR/$1"
        echo "--backup-threads=3" >> "$TEST_DIR/$2"
        When call generate_sst_cnf
        The status should be success
        The contents of file "$SST_CNF" should not include "[sst]"
        The contents of file "$SST_CNF" should not include "use-memory"
        The contents of file "$SST_CNF" should not include "backup-threads"
      End
    End

    Context "defaults parser errors"
      Parameters
        "sst"
        "sst xtrabackup mariabackup"
        "mysqld server mariadb mariadbd galera sst xtrabackup mariabackup"
      End
      It "fails closed on a parse error for $1"
        GALERA_SST_BACKUP_THREADS=2
        FAIL_GROUPS="$1"
        When call generate_sst_cnf
        The status should be failure
        The path "$SST_CNF" should not be exist
      End
    End

    Parameters
      "MARIADB_SST_USER" ""
      "MARIADB_SST_PASSWORD" ""
      "MARIADB_SST_USER" "user:name"
      "MARIADB_SST_PASSWORD" 'bad#comment'
      "MARIADB_SST_USER" 'bad;comment'
      "MARIADB_SST_PASSWORD" 'bad\nline'
      "MARIADB_SST_USER" 'bad\rline'
      "MARIADB_SST_USER" 'bad\\name'
      "MARIADB_SST_PASSWORD" 'bad\\pass'
      "MARIADB_SST_USER" "bad'name"
      "MARIADB_SST_PASSWORD" 'bad"pass'
      "MARIADB_SST_USER" 'bad`name'
      "MARIADB_SST_PASSWORD" 'bad pass'
      "MARIADB_SST_USER" 'bad\tname'
      "MARIADB_SST_PASSWORD" 'bad\001pass'
      "GALERA_SST_BACKUP_THREADS" "0"
      "GALERA_SST_BACKUP_THREADS" "1.5"
      "GALERA_SST_USE_MEMORY" "0M"
      "GALERA_SST_USE_MEMORY" "16Mi"
    End
    It "rejects unsafe or invalid $1 ($2)"
      printf -v "$1" '%b' "$2"
      When call generate_sst_cnf
      The status should be failure
      The path "$SST_CNF" should not be exist
    End
  End

  Describe "initdb"
    It "defensively escapes backslashes and quotes in SQL literals"
      When call _sql_escape "a'b\\c"
      The output should equal "a''b\\\\c"
    End

    Context "unsafe credentials"
      Parameters
        "a'b"
        'a\b'
      End
      It "rejects unsafe passwords before writing SQL ($1)"
        MARIADB_SST_PASSWORD="$1"
        When call prepare_sst_initdb_sql
        The status should be failure
        The path "$SST_INIT_SQL" should not be exist
      End
    End

    It "grants only the four global privileges locally"
      expected_sql="SET SESSION sql_log_bin=0;
SET SESSION sql_log_off=1;
SET SESSION slow_query_log=0;
CREATE USER IF NOT EXISTS 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
ALTER USER 'kb_sst'@'localhost' ACCOUNT UNLOCK;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';
FLUSH PRIVILEGES;
SET SESSION slow_query_log=DEFAULT;
SET SESSION sql_log_off=0;
SET SESSION sql_log_bin=1;"
      When call prepare_sst_initdb_sql
      The status should be success
      The contents of file "$SST_INIT_SQL" should equal "$expected_sql"
    End

    It "removes stale SQL when the datadir is already initialized"
      mkdir -p "$DATA_DIR/mysql" "$SST_RUN_DIR"
      touch "$SST_INIT_SQL"
      When call prepare_sst_initdb_sql
      The status should be success
      The path "$SST_INIT_SQL" should not be exist
    End

    It "is a no-op without an init file"
      When run bash ../scripts/galera-init-sst-user.sh
      The status should be success
    End

    It "reports the initdb error without echoing the failed account SQL or password"
      prepare_sst_initdb_sql
      export PATH="$TEST_DIR:$PATH"
      # MariaDB batch mode prints the failed statement unless explicitly disabled.
      printf '%s\n' '#!/bin/bash' \
        'sql=$(grep "^CREATE USER ") || exit 2' \
        'case " $* " in' \
        '  *" --skip-print-query-on-error "*) ;;' \
        '  *) echo "$sql" >&2 ;;' \
        'esac' \
        'echo "ERROR 1396 (HY000) CREATE USER failed" >&2' \
        'exit 17' > "$TEST_DIR/mariadb"
      chmod +x "$TEST_DIR/mariadb"
      When run bash ../scripts/galera-init-sst-user.sh
      The status should equal 17
      The output should not include "$MARIADB_SST_PASSWORD"
      The stderr should not include "$MARIADB_SST_PASSWORD"
      The stderr should equal "ERROR 1396 (HY000) CREATE USER failed"
      The path "$SST_INIT_SQL" should not be exist
    End

    Parameters
      "0"
      "1"
    End
    It "runs on the socket without passwords in argv and deletes the SQL on exit $1"
      export SST_INIT_SOCKET="$TEST_DIR/test socket" DB_RC="$1"
      export PATH="$TEST_DIR:$PATH"
      mkdir -p "$SST_RUN_DIR"
      echo "SELECT 1;" > "$SST_INIT_SQL"
      printf '%s\n' '#!/bin/bash' \
        '[ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] || exit 2' \
        'printf "%s\n" "$@"' 'cat' 'exit "$DB_RC"' > "$TEST_DIR/mariadb"
      chmod +x "$TEST_DIR/mariadb"
      When run bash ../scripts/galera-init-sst-user.sh
      The status should equal "$1"
      The output should equal "--protocol=socket
--skip-print-query-on-error
-S
$SST_INIT_SOCKET
-uroot
SELECT 1;"
      The path "$SST_INIT_SQL" should not be exist
    End
  End

  Describe "watcher account reconciliation"
    # Simulate state shared between socket sessions.
    timeout() {
      [ "$1" = 2 ] || return 1
      echo "${SST_USER_TICK:-0}" >> "$TEST_DIR/calls"
      shift
      "$@"
    }
    sleep() {
      echo "$1" >> "$TEST_DIR/sleeps"
    }
    mariadb() {
      case "$*" in
        *testonly*|*testroot*) return 1 ;;
      esac
      [ "$1" = --protocol=socket ] || return 1
      shift
      local skip=no
      if [ "$1" = --skip-print-query-on-error ]; then skip=yes; shift; fi
      [ "$1" = -S ] && [ "$2" = /test.sock ] || return 1
      case "$3" in
        -u"$MARIADB_SST_USER")
          [ "$MYSQL_PWD" = testonly ] && [[ "$*" = *"SHOW GRANTS FOR CURRENT_USER()"* ]] || return 1
          if [ -n "${GRANTEE:-}" ]; then
            echo "GRANT PROCESS, RELOAD, BINLOG MONITOR, LOCK TABLES ON *.* TO $GRANTEE"
          elif [ -f "$TEST_DIR/ready" ]; then
            echo 'GRANT PROCESS, RELOAD, BINLOG MONITOR, LOCK TABLES ON *.* TO `kb_sst`@`localhost`'
          elif [ -n "${PARTIAL:-}" ]; then
            echo "GRANT $PARTIAL ON *.* TO 'kb_sst'@'localhost'"
          else
            return 1
          fi
          ;;
        -uroot)
          [ "$MYSQL_PWD" = testroot ] && [ "$skip" = yes ] || return 1
          cat >> "$TEST_DIR/ddl"
          if [ "${CONFLICT:-}" = always ]; then return 1; fi
          if [ "${CONFLICT:-}" = once ] && [ ! -e "$TEST_DIR/tried" ]; then
            touch "$TEST_DIR/tried"
            return 1
          fi
          touch "$TEST_DIR/ready"
          if [ "${CONFLICT:-}" = replicated ]; then return 1; fi
          ;;
        *) return 1 ;;
      esac
    }

    Context "grant targets"
      Parameters
        '`kb_sst`@`localhost`' 0
        "'kb_sst'@'localhost'" 0
        "\"kb_sst\"@\"localhost\" IDENTIFIED BY PASSWORD '*2470C0C06DEE42FD1618BB99005ADCA2EC9D1E19'" 0
        '`kb_sst`@`%`' 1
        "'kb_sst'@'%'" 1
        "'kb_sst'@'127.0.0.1'" 1
        "'kb_sst'@'localhost.localdomain'" 1
        "'kb_sst'@'localhost'x" 1
        "'other'@'localhost'" 1
      End
      It "checks the exact grantee $1"
        GRANTEE="$1"
        When call _sst_user_grants_ok /test.sock
        The status should equal "$2"
      End
    End

    It "treats the account name literally"
      MARIADB_SST_USER=kb.sst
      GRANTEE='`kb_sst`@`localhost`'
      When call _sst_user_grants_ok /test.sock
      The status should be failure
    End

    It "stops on malformed credentials before connecting"
      prepare_sst_reconcile_marker
      MARIADB_SST_PASSWORD='unsafe password'
      When call ensure_sst_user_once /test.sock
      The status should equal 2
      The stderr should include "WARNING"
      The stderr should not include "$MARIADB_SST_PASSWORD"
      The path "$TEST_DIR/calls" should not be exist
      The path "$SST_MARKER" should not be exist
    End

    It "skips DDL when all grants are present"
      prepare_sst_reconcile_marker
      POD_NAME=galera-2
      touch "$TEST_DIR/ready"
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/ddl" should not be exist
      The path "$TEST_DIR/sleeps" should not be exist
      The path "$SST_MARKER" should not be exist
    End

    It "skips an existing rsync cluster without an SST secret"
      prepare_sst_reconcile_marker
      unset MARIADB_SST_PASSWORD
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/ddl" should not be exist
      The path "$SST_MARKER" should not be exist
    End

    Context "local per-pod repair"
      Parameters
        "0" "PROCESS, LOCK TABLES, BINLOG MONITOR"
        "1" "RELOAD, LOCK TABLES, BINLOG MONITOR"
        "2" "RELOAD, PROCESS, BINLOG MONITOR"
        "8" "RELOAD, PROCESS, LOCK TABLES"
      End
      It "repairs galera-$1 on the first tick without sleeping"
        POD_NAME="galera-$1"
        PARTIAL="$2"
        expected_sql="SET SESSION wsrep_on=OFF;
SET SESSION sql_log_bin=0;
SET SESSION sql_log_off=1;
SET SESSION slow_query_log=0;
CREATE USER IF NOT EXISTS 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY 'testonly';
ALTER USER 'kb_sst'@'localhost' ACCOUNT UNLOCK;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';
FLUSH PRIVILEGES;"
        When call ensure_sst_user_once /test.sock
        The status should be success
        The path "$TEST_DIR/sleeps" should not be exist
        The contents of file "$TEST_DIR/ddl" should equal "$expected_sql"
      End
    End

    It "skips duplicate DDL if grants converge externally before retry"
      POD_NAME=galera-2
      CONFLICT=once
      retry_after_external_repair() {
        local rc=0
        ensure_sst_user_once /test.sock || rc=$?
        [ "$rc" = 1 ] && [ -s "$TEST_DIR/ddl" ] || return 1
        rm "$TEST_DIR/ddl"
        touch "$TEST_DIR/ready"
        ensure_sst_user_once /test.sock
      }
      When call retry_after_external_repair
      The status should be success
      The path "$TEST_DIR/sleeps" should not be exist
      The path "$TEST_DIR/ddl" should not be exist
    End

    It "checks the final grants even if the DDL session exits non-zero"
      CONFLICT=replicated
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/sleeps" should not be exist
    End

    It "retries a failed DDL on the next tick"
      CONFLICT=once
      retry_conflict() {
        local rc=0
        ensure_sst_user_once /test.sock || rc=$?
        [ "$rc" = 1 ] && [ "$SST_USER_ATTEMPTS" = 1 ] || return 1
        ensure_sst_user_once /test.sock
      }
      When call retry_conflict
      The status should be success
      The path "$TEST_DIR/sleeps" should not be exist
    End

    Parameters
      "default" "1 2 4 8 16" 5
      "6" "1 2 4 8 16 24" 6
    End
    It "caps backoff at eight ticks and stops after $3 attempts"
      CONFLICT=always
      unset GALERA_SST_USER_MAX_ATTEMPTS
      if [ "$1" != default ]; then GALERA_SST_USER_MAX_ATTEMPTS="$1"; fi
      exhaust() {
        local i rc
        for ((i=1; i<=24; i++)); do
          rc=0
          ensure_sst_user_once /test.sock || rc=$?
          [ "$rc" = 1 ] || break
        done
        # Only due ticks may connect, each with one lookup, DDL and recheck.
        awk '++count[$1] == 1 {printf "%s%s", sep, $1; sep=" "}
             END {for (n in count) if (count[n] != 3) exit 1}' "$TEST_DIR/calls" || return 1
        return "$rc"
      }
      When call exhaust
      The status should equal 2
      The output should equal "$2"
      The stderr should equal "Galera watcher: WARNING: failed to reconcile local SST account after $3 attempts; stopping automatic retries."
      The stderr should not include "$MARIADB_SST_PASSWORD"
      The stderr should not include "CREATE USER"
      The path "$TEST_DIR/sleeps" should not be exist
    End
  End

  Describe "startup reconciliation and online rotation"
    setup_rotation_db() {
      export PATH="$TEST_DIR:$PATH"
      export KB_ACCOUNT_NAME=kb_sst KB_ACCOUNT_STATEMENT=update KB_ACCOUNT_PASSWORD=rotated
      export GALERA_ACCOUNT_PROVISION_CLI="$TEST_DIR/mariadb"
      echo "kb_sst:$MARIADB_SST_PASSWORD" > "$TEST_DIR/auth"
      cat > "$TEST_DIR/timeout" <<'MOCK'
#!/bin/sh
shift
exec "$@"
MOCK
      # Socket and TCP clients share account and in-memory SST auth state.
      cat > "$TEST_DIR/mariadb" <<'MOCK'
#!/bin/sh
case "$*" in
  *-ukb_sst*)
    [ -f "$TEST_DIR/password" ] && [ "$MYSQL_PWD" = "$(cat "$TEST_DIR/password")" ] || exit 1
    echo 'GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO `kb_sst`@`localhost`'
    exit 0 ;;
  *wsrep_sst_method*) echo mariabackup; exit 0 ;;
esac
[ "$MYSQL_PWD" = "$MARIADB_ROOT_PASSWORD" ] || exit 1
if [ "$1" = --protocol=socket ] && [ ! -e "$TEST_DIR/tried" ]; then
  touch "$TEST_DIR/tried"
  exit 1
fi
cd "$TEST_DIR" || exit 1
awk -F"'" '
  /^ALTER USER .* IDENTIFIED BY / { print $6 > "password" }
  /^SET GLOBAL wsrep_sst_auth = / { print $2 > "auth" }
'
MOCK
      chmod +x "$TEST_DIR/timeout" "$TEST_DIR/mariadb"
    }
    BeforeEach setup_rotation_db

    rotate() {
      /bin/sh "$SHELLSPEC_CWD/addons/mariadb/scripts/galera-account-provision.sh"
    }

    reconcile_then_rotate() {
      local rc=0
      prepare_sst_reconcile_marker || return 1
      [ "$1" != exhaust ] || GALERA_SST_USER_MAX_ATTEMPTS=1
      ensure_sst_user_once /test.sock || rc=$?
      [ -e "$TEST_DIR/tried" ] || return 1
      if [ "$1" = converge ]; then
        [ "$rc" = 1 ] && [ -e "$SST_MARKER" ] || return 1
        if rotate; then return 1; fi
        ensure_sst_user_once /test.sock || return 1
      else
        [ "$rc" = 2 ] || return 1
      fi
      [ ! -e "$SST_MARKER" ] || return 1
      rotate || return 1
      MYSQL_PWD="$KB_ACCOUNT_PASSWORD" mariadb -ukb_sst -e "SELECT 1" >/dev/null || return 1
      ! MYSQL_PWD="$MARIADB_SST_PASSWORD" mariadb -ukb_sst -e "SELECT 1" >/dev/null
    }

    Parameters
      converge "deferring rotation"
      exhaust "stopping automatic retries"
    End
    It "allows only the rotated password after watcher $1"
      When call reconcile_then_rotate "$1"
      The status should be success
      The stderr should include "$2"
      The contents of file "$TEST_DIR/auth" should equal "kb_sst:$KB_ACCOUNT_PASSWORD"
    End
  End

  Describe "entrypoint"
    start_node() {
      # Stop the forked watcher before it touches the host socket.
      _clear_stale_markers_on_start() { exit 0; }
      printf '%s\n' '#!/bin/bash' \
        '[ -z "${MARIADB_SST_PASSWORD+x}" ] || exit 2' \
        '[ "$1" = mariadbd ] || exit 3' \
        'printf "%s\n" "$@" > "$TEST_DIR/args"' > "$TEST_DIR/docker-entrypoint.sh"
      chmod +x "$TEST_DIR/docker-entrypoint.sh"
      export PATH="$TEST_DIR:$PATH"
      echo "--wsrep_sst_method=$1" > "$TEST_DIR/mysqld"
      ( main ) >/dev/null || return 1
      if [ "$1" = mariabackup ]; then
        local dir
        for dir in lost+found log binlog tmp; do
          grep -Fxq -- "--ignore-db-dirs=$dir" "$TEST_DIR/args" || return 1
        done
      fi
      sed -n '2p' "$TEST_DIR/args"
    }

    It "puts the memory file first and scrubs both PVC residue and the PID 1 environment"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      When call start_node mariabackup
      The status should be success
      The output should equal "--defaults-extra-file=$SST_CNF"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=lost+found"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=log"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=binlog"
      The contents of file "$TEST_DIR/args" should include "--ignore-db-dirs=tmp"
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$SST_CNF" should be exist
      The path "$SST_INIT_SQL" should be exist
      The path "$SST_MARKER" should be exist
    End

    It "cleans memory on rsync fallback while still preparing a fresh user"
      mkdir -p "$SST_RUN_DIR"
      touch "$SST_CNF"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The contents of file "$TEST_DIR/args" should not include "--ignore-db-dirs"
      The path "$SST_CNF" should not be exist
      The path "$SST_INIT_SQL" should be exist
      The path "$SST_MARKER" should be exist
    End

    It "can join an existing rsync cluster without an SST secret"
      unset MARIADB_SST_USER MARIADB_SST_PASSWORD
      mkdir -p "$DATA_DIR/mysql" "$SST_RUN_DIR"
      touch "$SST_MARKER"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The contents of file "$TEST_DIR/args" should not include "--ignore-db-dirs"
      The path "$SST_INIT_SQL" should not be exist
      The path "$SST_MARKER" should not be exist
    End

    It "refuses to start mariabackup without a password"
      unset MARIADB_SST_PASSWORD
      When call start_node mariabackup
      The status should be failure
      The path "$TEST_DIR/args" should not be exist
    End

    It "cleans up PVC credentials even when parsing prevents startup"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      FAIL_GROUPS="mysqld server mariadb mariadbd galera"
      When call start_node mariabackup
      The status should be failure
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$TEST_DIR/args" should not be exist
    End
  End
End

Describe "Galera SST Helm values"
  Include ../scripts/galera-start.sh

  prepare_chart() {
    local addons="${SHELLSPEC_CWD:?}/addons"
    tmp_dir=$(mktemp -d) || return 1
    chart="$tmp_dir/mariadb"
    mkdir "$chart" || return 1
    cp -R "$addons/kblib" "$tmp_dir/" || return 1
    (set -o pipefail
     tar -C "$addons/mariadb" --exclude=charts --exclude=Chart.lock -cf - . | tar -C "$chart" -xf -) || return 1
    helm dependency build --skip-refresh "$chart" >/dev/null || return 1
  }
  cleanup_chart() { rm -rf "${tmp_dir:?}"; }
  BeforeAll prepare_chart
  AfterAll cleanup_chart

  check_templates() {
    local expected="$1"
    shift
    helm template mariadb "$chart" "$@" > "$tmp_dir/rendered.yaml" || return 1
    ruby -ryaml -e '
      chart, manifest, method = ARGV
      chart_version = YAML.load_file(chart).fetch("version")
      version = chart_version.tr("+._", "---")
      docs = YAML.load_stream(File.read(manifest)).compact
      lookup = lambda do |kind, name|
        matches = docs.select { |d| d["kind"] == kind && d.dig("metadata", "name") == name }
        abort "expected one #{kind} #{name}" unless matches.size == 1
        matches.first
      end
      config = "mariadb-galera-config-template"
      scripts = "mariadb-galera-scripts"
      data = {}
      ["", "-#{version}"].each do |suffix|
        [config, scripts].each do |base|
          cm = lookup.call("ConfigMap", base + suffix)
          abort "missing keep on #{base + suffix}" unless cm.dig("metadata", "annotations", "helm.sh/resource-policy") == "keep"
          data[base + suffix] = cm.fetch("data")
        end
        expected = suffix.empty? ? "rsync" : method
        abort "unexpected SST method" unless data[config + suffix].fetch("my.cnf").scan(/^wsrep_sst_method\s*=\s*(\S+)/).flatten == [expected]
      end
      abort "scripts differ" unless data[scripts].keys.sort == %w[galera-account-provision.sh galera-init-sst-user.sh galera-member-join.sh galera-member-leave.sh galera-prestop.sh galera-roleprobe.sh galera-start.sh] && data[scripts] == data["#{scripts}-#{version}"]
      spec = docs.find { |d| d["kind"] == "ComponentDefinition" && d.dig("metadata", "name").start_with?("mariadb-galera-") }.fetch("spec")
      accounts = spec.fetch("systemAccounts").to_h { |a| [a.fetch("name"), a] }
      sst = accounts.fetch("kb_sst")
      abort "wrong kb_sst rotation" unless sst["initAccount"] == true && sst["statement"] == {"update" => "update"}
      abort "unexpected root statement" if accounts.fetch("root").key?("statement")
      action = spec.dig("lifecycleActions", "accountProvision", "exec")
      abort "wrong rotation command" unless action["container"] == "mariadb" && action["command"] == ["/bin/sh", "/scripts/galera-account-provision.sh"]
      abort "wrong rotation targets or image" unless action["targetPodSelector"] == "All" && !action.key?("image")
      standalone = lookup.call("ComponentDefinition", "mariadb-#{chart_version}").dig("spec", "lifecycleActions", "accountProvision", "exec")
      command = standalone.fetch("command")
      abort "standalone provision changed" unless command.first(2) == ["/bin/sh", "-c"] && !command.fetch(2).empty? && !standalone.key?("targetPodSelector")
      abort "wrong preStop command" unless spec.dig("runtime", "containers", 0, "lifecycle", "preStop", "exec", "command") == ["/bin/bash", "/scripts/galera-prestop.sh"]
      abort "wrong config binding" unless spec.dig("configs", 0, "name") == "mariadb-galera-config" && spec.dig("configs", 0, "template") == "#{config}-#{version}"
      abort "wrong script binding" unless spec.dig("scripts", 0, "name") == scripts && spec.dig("scripts", 0, "template") == "#{scripts}-#{version}"
      pd = lookup.call("ParametersDefinition", "mariadb-galera-pd").fetch("spec")
      abort "SST must require restart" unless pd.fetch("staticParameters").include?("wsrep_sst_method") && !pd.fetch("dynamicParameters").include?("wsrep_sst_method")
    ' "$chart/Chart.yaml" "$tmp_dir/rendered.yaml" "$expected"
  }

  It "pins legacy templates to rsync and binds new clusters to versioned mariabackup templates"
    When call check_templates mariabackup
    The status should be success
  End

  It "supports the rsync fallback on upgrade"
    When call check_templates rsync --is-upgrade --set galera.sst.method=rsync
    The status should be success
  End

  It "requires a persisted rsync override to roll an existing cluster before the SST Secret arrives"
    DATA_DIR="$tmp_dir/data"
    SST_RUN_DIR="$tmp_dir/run"
    GALERA_CONF_FILE="$tmp_dir/my.cnf"
    POD_NAME=galera-0
    unset MARIADB_SST_USER MARIADB_SST_PASSWORD PEER_FQDNS
    chown() { :; }
    _clear_stale_markers_on_start() { exit 0; }

    # Read the rendered option without requiring a local MariaDB installation.
    my_print_defaults() {
      [ "$1" = "--defaults-file=$GALERA_CONF_FILE" ] && [ "$2" = mysqld ] || return 1
      awk '
        /^\[/ { server = ($0 == "[mysqld]") }
        server && $1 == "wsrep_sst_method" { print "--" $1 "=" $3; found = 1 }
        END { exit !found }
      ' "$GALERA_CONF_FILE"
    }

    migrate() {
      mkdir -p "$DATA_DIR/mysql" || return 1
      export PATH="$tmp_dir:$PATH" tmp_dir
      printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$@" > "$tmp_dir/args"' > "$tmp_dir/docker-entrypoint.sh"
      chmod +x "$tmp_dir/docker-entrypoint.sh" || return 1
      helm template mariadb "$chart" --is-upgrade --show-only templates/configmap.yaml > "$tmp_dir/configs.yaml" || return 1
      ruby -ryaml -e '
        docs = YAML.load_stream(File.read(ARGV.first)).compact
        cm = docs.find { |d| d.dig("metadata", "name").start_with?("mariadb-galera-config-template-") }
        puts cm.fetch("data").fetch("my.cnf")
      ' "$tmp_dir/configs.yaml" > "$GALERA_CONF_FILE" || return 1

      resolve_effective_sst_method || return 1
      ( main ) >/dev/null && return 1
      [ ! -e "$tmp_dir/args" ] || return 1

      # ComponentParameter applies the explicit assignment over the new template.
      sed '/^\[mysqld\]/,/^\[/s/^wsrep_sst_method *=.*/wsrep_sst_method = rsync/' \
        "$GALERA_CONF_FILE" > "$tmp_dir/pinned.cnf" || return 1
      GALERA_CONF_FILE="$tmp_dir/pinned.cnf"
      resolve_effective_sst_method || return 1
      ( main ) >/dev/null
    }
    When call migrate
    The status should be success
    The output should equal "mariabackup
rsync"
    The contents of file "$tmp_dir/args" should include "mariadbd"
    The contents of file "$tmp_dir/args" should not include "--defaults-extra-file"
    The path "$SST_RUN_DIR/sst.cnf" should not be exist
  End

  It "wires the account, tmpfs, init hook and tuning into the Galera component on upgrade"
    When run helm template mariadb "$chart" --is-upgrade --show-only templates/cmpd-galera.yaml --set galera.sst.useMemory=256M --set galera.sst.backupThreads=2
    The status should be success
    The output should include "name: kb_sst"
    The output should include "name: MARIADB_SST_USER"
    The output should include "name: MARIADB_SST_PASSWORD"
    The output should include "medium: Memory"
    The output should include "sizeLimit: 1Mi"
    The output should include "mountPath: /run/mariadb-sst"
    The output should include "mountPath: /docker-entrypoint-initdb.d/10-galera-sst-user.sh"
    The output should include "subPath: galera-init-sst-user.sh"
    The output should include 'value: "256M"'
    The output should include 'value: "2"'
  End

  render_invalid() { helm template mariadb "$chart" --set "$1" >/dev/null; }
  Parameters
    "galera.sst.method=invalid"
    "galera.sst.method="
    "galera.sst.useMemory=16Mi"
    "galera.sst.useMemory=0M"
    "galera.sst.useMemory=0"
    "galera.sst.backupThreads=0"
    "galera.sst.backupThreads=1.5"
    "galera.sst.backupThreads=-1"
  End
  It "rejects [$1] at render time"
    When call render_invalid "$1"
    The status should be failure
    The stderr should include "invalid ${1%%=*}"
  End
End
