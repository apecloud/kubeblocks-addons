# shellcheck shell=bash

Describe 'MySQL logical backup and restore arguments'
  setup_tools() {
    scratch=$(mktemp -d)
    script_dir="${SHELLSPEC_CWD:?}/addons/mysql/dataprotection"
    export scratch
    touch "$scratch/db.t1" "$scratch/db.t2"
    export DP_DB_HOST='mysql host' DP_DB_PORT=3306
    export DP_DB_USER='backup user' MYSQL_ADMIN_USER='restore user'
    export DP_DB_PASSWORD='dummy backup [*]' MYSQL_ADMIN_PASSWORD='dummy restore [*]'
    export DP_BACKUP_INFO_FILE="$scratch/progress" DP_BACKUP_NAME=test
    export threads=0 tables='db.t?' databases='sales archive,other' drop_table=FAIL
    export trx_tables='' no_data=''

    mydumper() { printf '%s\n' "$@" >"$scratch/mydumper.args"; }
    myloader() { printf '%s\n' "$@" >"$scratch/myloader.args"; cat >/dev/null; }
    datasafed() {
      echo "$1" >>"$scratch/datasafed.calls"
      case "$1" in
        push) cat >/dev/null ;;
        pull) printf stream ;;
        stat) echo 'TotalSize 6' ;;
      esac
    }
    # The script tees stderr to a fixed path in the product container.
    tee() { cat; }
    export -f mydumper myloader datasafed tee
  }

  BeforeEach 'setup_tools'
  AfterEach 'rm -rf "$scratch"'

  run_script() {
    (cd "$scratch" && bash "$script_dir/mysql-$1.sh") >"$scratch/output" 2>&1
  }

  check_backup_arguments() {
    run_script mydumper || return 1
    printf '%s\n' -h "$DP_DB_HOST" -u "$DP_DB_USER" -p "$DP_DB_PASSWORD" -P "$DP_DB_PORT" \
      --stream --build-empty-files --chunk-filesize 256 --threads=0 --triggers --routines \
      -T "$tables" -B "$databases" | cmp -s - "$scratch/mydumper.args"
  }

  check_restore_arguments() {
    run_script myloader || return 1
    printf '%s\n' --stream -h "$DP_DB_HOST" -u "$MYSQL_ADMIN_USER" -p "$MYSQL_ADMIN_PASSWORD" \
      -P "$DP_DB_PORT" --regex '^(?!(kubeblocks\.kb_health_check$))' \
      --threads=0 -T "$tables" -o "$drop_table" | cmp -s - "$scratch/myloader.args"
  }

  It 'preserves each backup filter and connection argument'
    When call check_backup_arguments
    The status should be success
  End

  It 'preserves each restore filter and connection argument'
    When call check_restore_arguments
    The status should be success
  End

  count_flag() {
    grep -Fxc -- "$2" "$scratch/$1.args" || :
  }

  check_flags() {
    local value expected
    for value in 1 t T true True TRUE 0 f F false False FALSE ''; do
      case "$value" in
        1|t|T|true|True|TRUE) expected=1 ;;
        *) expected=0 ;;
      esac
      trx_tables="$value" no_data='' run_script mydumper || return 1
      [ "$(count_flag mydumper --trx-tables)" = "$expected" ] || return 1
      [ "$(count_flag mydumper --no-data)" = 0 ] || return 1
      trx_tables='' no_data="$value" run_script mydumper || return 1
      [ "$(count_flag mydumper --trx-tables)" = 0 ] || return 1
      [ "$(count_flag mydumper --no-data)" = "$expected" ] || return 1
      no_data="$value" run_script myloader || return 1
      [ "$(count_flag myloader --no-data)" = "$expected" ] || return 1
    done
  }

  It 'maps every supported boolean spelling to the corresponding flag'
    When call check_flags
    The status should be success
  End

  check_invalid_boolean() {
    local tool=$1 parameter=$2
    export "$parameter=invalid"
    if run_script "$tool"; then return 1; fi
    grep -Fq "$parameter" "$scratch/output" &&
      [ ! -e "$scratch/$tool.args" ] && [ ! -e "$scratch/datasafed.calls" ]
  }

  Parameters
    mydumper trx_tables
    mydumper no_data
    myloader no_data
  End

  It 'rejects invalid values before invoking stream tools'
    When call check_invalid_boolean "$1" "$2"
    The status should be success
  End
End
