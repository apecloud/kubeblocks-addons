# shellcheck shell=bash

Describe "ORC bootstrap SQL literals"
  prepare_capture() {
    tmp_dir=$(mktemp -d)
    export PATH="$tmp_dir:$PATH" CALLS="$tmp_dir/calls" SQL_FILE="$tmp_dir/sql"
    : >"$CALLS"
    cat >"$tmp_dir/mysql" <<'SH'
#!/bin/sh
# Probe and write must use the same login and port as the original action.
if [ "$ACTION" = account ]; then
  [ "$1" = -P ] && [ "$2" = 3306 ] || exit 80
  shift 2
fi
[ "$1" = -u ] && [ "$2" = "$MYSQL_ROOT_USER" ] && [ "$3" = "-p$MYSQL_ROOT_PASSWORD" ] || exit 81
shift 3
if [ "$#" -eq 0 ]; then
  echo write >>"$CALLS"
  cat >"$SQL_FILE"
else
  echo probe >>"$CALLS"
  [ "$#" -eq 4 ] && [ "$1" = --batch ] && [ "$2" = --skip-column-names ] &&
    [ "$3" = -e ] && [ "$4" = 'SELECT @@SESSION.sql_mode' ] || exit 82
  echo 'mysql: [Warning] command-line password' >&2
  printf '%s\n' "$MODE"
  exit "$PROBE_STATUS"
fi
SH
    cat >"$tmp_dir/date" <<'SH'
#!/bin/sh
case "$1" in
  +%s) echo 100 ;;
  *) echo '2000-01-01 00:00:00+00:00' ;;
esac
SH
    chmod +x "$tmp_dir/mysql" "$tmp_dir/date"
    script="$SHELLSPEC_CWD/addons/mysql/scripts/init-mysql-instance-for-orc.sh"
  }
  BeforeEach 'prepare_capture'
  AfterEach 'rm -rf "$tmp_dir"'

  set_fixture() {
    export ACTION=$1 MYSQL_MAJOR=$2 PROBE_STATUS=0
    local raw encoded
    IFS= read -r raw <<'VALUE'
'\n\'end\
VALUE
    case "$3" in
      escapes)
        MODE=STRICT_TRANS_TABLES
        IFS= read -r encoded <<'VALUE'
''\\n\\''end\\
VALUE
        ;;
      literal)
        MODE=NO_BACKSLASH_ESCAPES,STRICT_TRANS_TABLES
        IFS= read -r encoded <<'VALUE'
''\n\''end\
VALUE
        ;;
      simple) MODE=STRICT_TRANS_TABLES; raw="'"; encoded="''" ;;
    esac
    export MODE MYSQL_ROOT_USER="root$raw" MYSQL_ROOT_PASSWORD="login$raw"
    export ORC_TOPOLOGY_USER="orc$raw" ORC_TOPOLOGY_PASSWORD="topology$raw" MASTER_HOST="host$raw"
    if [ "$ACTION" = account ]; then
      # This login-only backslash must not trigger a query for a simple topology account.
      MYSQL_ROOT_PASSWORD="$MYSQL_ROOT_PASSWORD\\"
      cat >"$tmp_dir/expected" <<SQL
set SQL_LOG_BIN=off;
CREATE USER IF NOT EXISTS 'orc$encoded'@'%' IDENTIFIED BY 'topology$encoded';
ALTER USER 'orc$encoded'@'%' IDENTIFIED BY 'topology$encoded';
GRANT SUPER, PROCESS, REPLICATION SLAVE, REPLICATION CLIENT, RELOAD ON *.* TO 'orc$encoded'@'%';
GRANT SELECT ON mysql.slave_master_info TO 'orc$encoded'@'%';
GRANT DROP ON _pseudo_gtid_.* to 'orc$encoded'@'%';
FLUSH PRIVILEGES;
set SQL_LOG_BIN=on;
SQL
    else
      local options=MASTER_AUTO_POSITION=1,
      if [ "$MYSQL_MAJOR" != 5.7 ]; then
        options='SOURCE_AUTO_POSITION=1,
SOURCE_SSL=1,'
      fi
      cat >"$tmp_dir/expected" <<SQL
SET GLOBAL READ_ONLY=1;
SET GLOBAL SUPER_READ_ONLY=1;
STOP SLAVE;
CHANGE MASTER TO
$options
MASTER_CONNECT_RETRY=1,
MASTER_RETRY_COUNT=86400,
MASTER_HOST='host$encoded',
MASTER_PORT=3306,
MASTER_USER='root$encoded',
MASTER_PASSWORD='login$encoded';
START SLAVE;
SQL
    fi
  }

  run_batch() {
    set_fixture "$@"
    bash -c '
      source "$1"
      if [[ $ACTION == account ]]; then create_mysql_user; else change_master "$MASTER_HOST"; fi
    ' bash "$script" >"$tmp_dir/log" 2>"$tmp_dir/stderr" || return $?
    cmp -s "$tmp_dir/expected" "$SQL_FILE" || return 83
    paste -sd, "$CALLS"
  }

  Describe "account creation and replication configuration"
    Parameters
      account 8.0 escapes probe,write
      account 8.0 literal probe,write
      account 8.0 simple write
      replica 5.7 escapes probe,write
      replica 5.7 literal probe,write
      replica 8.0 escapes probe,write
      replica 8.0 literal probe,write
      replica 8.0 simple write
    End
    It "writes exact SQL and preserves login arguments for $1 / $2 / $3"
      When call run_batch "$1" "$2" "$3"
      The status should be success
      The output should equal "$4"
    End
  End

  run_failed_setup() {
    set_fixture "$1" 8.0 escapes
    export PROBE_STATUS=37
    bash -c '
      set +e
      source "$1"
      if [[ $ACTION == account ]]; then
        POD_NAME=mysql-0
        find_cluster_master() { return 1; }
        register_cluster_in_orchestrator() { echo register >>"$CALLS"; }
      else
        POD_NAME=mysql-1
        find_cluster_master() { echo mysql-0:3306; }
        create_mysql_user() { :; }
        sleep() { echo discovery >>"$CALLS"; exit 90; }
      fi
      setup_master_slave
      echo completed >>"$CALLS"
    ' bash "$script" >"$tmp_dir/log" 2>"$tmp_dir/stderr"
    local status=$?
    paste -sd, "$CALLS"
    return "$status"
  }

  Describe "an unreadable session mode"
    Parameters
      account
      replica
    End
    It "terminates the sourced $1 bootstrap before writing or continuing"
      When call run_failed_setup "$1"
      The status should equal 37
      The output should equal probe
    End
  End
End
