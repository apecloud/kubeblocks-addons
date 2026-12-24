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
    It "keeps rsync when my.cnf is missing"
      command rm "$GALERA_CONF_FILE"
      FAIL_GROUPS="mysqld mariadb"
      When call resolve_effective_sst_method
      The status should be success
      The output should equal "rsync"
    End

    It "fails when an existing my.cnf cannot be parsed"
      FAIL_GROUPS="mysqld mariadb"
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
      The output should equal "drwx------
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
        "mysqld mariadb server sst xtrabackup mariabackup"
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
    It "escapes backslashes and quotes and grants only the four global privileges locally"
      MARIADB_SST_PASSWORD="a'b\\c"
      When call prepare_sst_initdb_sql
      The status should be success
      The contents of file "$SST_INIT_SQL" should include "SET SESSION sql_log_bin=0;"
      The contents of file "$SST_INIT_SQL" should include "CREATE USER IF NOT EXISTS 'kb_sst'@'localhost'"
      The contents of file "$SST_INIT_SQL" should include "ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY 'a''b\\\\c';"
      The contents of file "$SST_INIT_SQL" should include "ALTER USER 'kb_sst'@'localhost' ACCOUNT UNLOCK;"
      The contents of file "$SST_INIT_SQL" should include "GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'kb_sst'@'localhost';"
      The contents of file "$SST_INIT_SQL" should include "FLUSH PRIVILEGES;"
      The contents of file "$SST_INIT_SQL" should include "SET SESSION sql_log_bin=1;"
      The contents of file "$SST_INIT_SQL" should not include "@'%'"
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
    # Simulate state shared between socket sessions, including a concurrent TOI.
    timeout() {
      [ "$1" -gt 0 ] && [ "$1" -le 5 ] || return 1
      shift
      "$@"
    }
    sleep() {
      echo "$1" >> "$TEST_DIR/sleeps"
      if [ "${OTHER_DONOR:-}" = yes ]; then touch "$TEST_DIR/ready"; fi
    }
    mariadb() {
      case "$*" in
        *testonly*|*testroot*) return 1 ;;
      esac
      [ "$1" = --protocol=socket ] && [ "$2" = -S ] && [ "$3" = /test.sock ] || return 1
      case "$4" in
        -ukb_sst)
          [ "$MYSQL_PWD" = testonly ] && [[ "$*" = *"SHOW GRANTS FOR CURRENT_USER()"* ]] || return 1
          if [ -f "$TEST_DIR/ready" ]; then
            echo "GRANT PROCESS, RELOAD, BINLOG MONITOR, LOCK TABLES ON *.* TO 'kb_sst'@'localhost'"
          elif [ -n "${PARTIAL:-}" ]; then
            echo "GRANT $PARTIAL ON *.* TO 'kb_sst'@'localhost'"
          else
            return 1
          fi
          ;;
        -uroot)
          [ "$MYSQL_PWD" = testroot ] || return 1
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

    It "skips DDL and stagger when all grants are present"
      POD_NAME=galera-2
      touch "$TEST_DIR/ready"
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/ddl" should not be exist
      The path "$TEST_DIR/sleeps" should not be exist
    End

    It "skips an existing rsync cluster without an SST secret"
      unset MARIADB_SST_PASSWORD
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/ddl" should not be exist
    End

    Context "staggered repair"
      Parameters
        "1" "2" "PROCESS, LOCK TABLES, BINLOG MONITOR"
        "2" "4" "RELOAD, LOCK TABLES, BINLOG MONITOR"
        "3" "6" "RELOAD, PROCESS, BINLOG MONITOR"
        "4" "8" "RELOAD, PROCESS, LOCK TABLES"
        "8" "10" ""
      End
      It "repairs a missing grant or failed login on galera-$1 even under rsync"
        POD_NAME="galera-$1"
        PARTIAL="$3"
        echo "--wsrep-sst-method=rsync" > "$TEST_DIR/mysqld"
        When call ensure_sst_user_once /test.sock
        The status should be success
        The contents of file "$TEST_DIR/sleeps" should equal "$2"
        The contents of file "$TEST_DIR/ddl" should include "ALTER USER 'kb_sst'@'localhost' IDENTIFIED BY"
        The contents of file "$TEST_DIR/ddl" should include "GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.*"
        The contents of file "$TEST_DIR/ddl" should not include "wsrep_on"
      End
    End

    It "checks grants again after staggering to avoid duplicate DDL"
      POD_NAME=galera-2
      OTHER_DONOR=yes
      When call ensure_sst_user_once /test.sock
      The status should be success
      The contents of file "$TEST_DIR/sleeps" should equal "4"
      The path "$TEST_DIR/ddl" should not be exist
    End

    It "checks the final grants when a peer commits during a DDL conflict"
      CONFLICT=replicated
      When call ensure_sst_user_once /test.sock
      The status should be success
      The path "$TEST_DIR/sleeps" should not be exist
    End

    Parameters
      "once" "0"
      "always" "1"
    End
    It "retries only once when DDL conflicts ($1)"
      CONFLICT="$1"
      reconcile() {
        local rc=0
        ensure_sst_user_once /test.sock || rc=$?
        grep -c 'CREATE USER' "$TEST_DIR/ddl"
        return "$rc"
      }
      When call reconcile
      The status should equal "$2"
      The output should equal "2"
      The contents of file "$TEST_DIR/sleeps" should equal "1"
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
      local dir
      for dir in lost+found log binlog tmp; do
        grep -Fxq -- "--ignore-db-dirs=$dir" "$TEST_DIR/args" || return 1
      done
      sed -n '2p' "$TEST_DIR/args"
    }

    It "puts the memory file first and scrubs both PVC residue and the PID 1 environment"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      When call start_node mariabackup
      The status should be success
      The output should equal "--defaults-extra-file=$SST_CNF"
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$SST_CNF" should be exist
      The path "$SST_INIT_SQL" should be exist
    End

    It "cleans memory on rsync fallback while still preparing a fresh user"
      mkdir -p "$SST_RUN_DIR"
      touch "$SST_CNF"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The path "$SST_CNF" should not be exist
      The path "$SST_INIT_SQL" should be exist
    End

    It "can join an existing rsync cluster without an SST secret"
      unset MARIADB_SST_USER MARIADB_SST_PASSWORD
      mkdir -p "$DATA_DIR/mysql"
      When call start_node rsync
      The status should be success
      The output should include "--wsrep-cluster-address="
      The contents of file "$TEST_DIR/args" should not include "--defaults-extra-file"
      The path "$SST_INIT_SQL" should not be exist
    End

    It "refuses to start mariabackup without a password"
      unset MARIADB_SST_PASSWORD
      When call start_node mariabackup
      The status should be failure
      The path "$TEST_DIR/args" should not be exist
    End

    It "cleans up PVC credentials even when parsing prevents startup"
      touch "$DATA_DIR/.galera-sst-auth.cnf"
      FAIL_GROUPS="mysqld mariadb"
      When call start_node mariabackup
      The status should be failure
      The path "$DATA_DIR/.galera-sst-auth.cnf" should not be exist
      The path "$TEST_DIR/args" should not be exist
    End
  End
End

Describe "Galera SST Helm values"
  chart="${SHELLSPEC_CWD:?}/addons/mariadb"
  missing_helm() { ! command -v helm >/dev/null 2>&1; }
  missing_kblib() { ! ls "$chart"/charts/kblib* >/dev/null 2>&1; }
  Skip if "helm not available" missing_helm
  Skip if "run helm dependency build addons/mariadb first" missing_kblib

  render_method() {
    helm template mariadb "$chart" --show-only templates/configmap.yaml "$@" |
      awk '$1 == "wsrep_sst_method" {print $3}'
  }

  It "defaults to mariabackup"
    When call render_method
    The status should be success
    The output should equal "mariabackup"
  End

  It "supports the rsync fallback"
    When call render_method --set galera.sst.method=rsync
    The status should be success
    The output should equal "rsync"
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

  Parameters
    "galera.sst.method=invalid"
    "galera.sst.method="
  End
  It "rejects [$1] at render time"
    When run helm template mariadb "$chart" --set "$1"
    The status should be failure
    The stderr should include "invalid galera.sst.method"
  End
End
