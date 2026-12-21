# shellcheck shell=bash

Describe "OceanBase CE tenant backup preparation"
  setup() {
    workdir=$(mktemp -d "$SHELLSPEC_TMPBASE/obce.XXXXXX")
    calls="$workdir/calls"
    # Exercise the actual tenant pipeline and EXIT trap, stopping before backup starts.
    sed '/^# step 2/,$d' ../dataprotection/backup.sh > "$workdir/prepare.sh"
  }
  BeforeEach 'setup'

  detect_mysql_bin() { OB_MYSQL_BIN=mock_mysql; }
  get_pod_ordinal() { echo 0; }
  DP_log() { :; }
  analysisToolConfig() { :; }
  getDestURL() { echo "s3://bucket/$1/$2/$3?access_id=test-id&access_key=test-secret"; }
  sleep() { printf 'sleep%s ' "$1" >> calls; }

  mock_mysql() {
    local sql="${!#}" step
    local prefix="SET SESSION ob_query_timeout=1000000000; ALTER SYSTEM SET"
    case "$sql" in
      "SELECT tenant_id, tenant_name,"*) printf '1002\tapp\tARCHIVELOG\n'; return ;;
      "SELECT status FROM "*) echo STOP; return ;;
      "SELECT count(*) FROM oceanbase.CDB_OB_ARCHIVE_DEST "*) echo 0; return ;;
      "$prefix LOG_ARCHIVE_DEST=\"LOCATION=$(getDestURL archive app 1002)\" TENANT=app;") step=archive ;;
      "ALTER SYSTEM SET LOG_ARCHIVE_DEST_STATE='ENABLE' TENANT=app;") step=enable ;;
      "$prefix DATA_BACKUP_DEST=\"$(getDestURL data app)\" TENANT=app;") step=data ;;
      "ALTER SYSTEM SET LOG_ARCHIVE_DEST_STATE='DEFER' TENANT = app;") printf 'defer ' >> calls; return ;;
      *) printf 'unexpected ' >> calls; return 1 ;;
    esac
    # Client subprocesses share the call trace and failure count via files.
    printf '%s ' "$step" >> calls
    echo "$sql"
    echo "$*" >&2
    if [[ $step == "$fail_step" && $(<remaining) -gt 0 ]]; then
      echo "$(( $(<remaining) - 1 ))" > remaining
      echo "$diagnostic" >&2
      return 7
    fi
    return 0
  }

  prepare() {
    cd "$workdir" || return 1
    export DP_DB_PASSWORD=test-password DP_BACKUP_INFO_FILE=backup.info PLUS_ARCHIVELOG=true
    export fail_step="${1:-}" diagnostic="${3:-}"
    echo "${2:-0}" > remaining
    # A fresh shell keeps errexit active even when the test inspects the exit status.
    bash -e -c "$(declare -f detect_mysql_bin get_pod_ordinal DP_log analysisToolConfig getDestURL sleep mock_mysql)
      source ./prepare.sh"
  }

  It "sets both timeouts in the destination sessions and enables once without a timeout"
    When run prepare
    The status should be success
    The contents of file "$calls" should equal "archive enable data defer "
    The path "$workdir/backup.info.exit" should not be exist
    The stderr should be blank
    The output should not include "ALTER SYSTEM"
    The output should not include "test-password"
  End

  Context "Transient timeouts"
    Parameters
      archive 1 'ERROR 4012 (HY000) at line 1: Timeout' 'archive sleep5 archive enable data defer '
      archive 2 'ERROR 4012 (HY000)' 'archive sleep5 archive sleep5 archive enable data defer '
      data 1 'Timeout' 'archive enable data sleep5 data defer '
    End
    It "recovers from $2 failed $1 attempts with $3"
      When run prepare "$1" "$2" "$3"
      The status should be success
      The contents of file "$calls" should equal "$4"
      The path "$workdir/backup.info.exit" should not be exist
      The stderr should be blank
      The output should include "attempt 1/3"
      The output should not include "ALTER SYSTEM"
      The output should not include "s3://"
      The output should not include "test-secret"
      The output should not include "test-password"
    End
  End

  Context "Persistent timeouts"
    Parameters
      archive 'archive sleep5 archive sleep5 archive defer '
      data 'archive enable data sleep5 data sleep5 data defer '
      enable 'archive enable defer '
    End
    It "stops after the allowed $1 attempts and marks the failed backup"
      When run prepare "$1" 4 'ERROR 4012 (HY000) at line 1: Timeout'
      The status should equal 1
      The contents of file "$calls" should equal "$2"
      The path "$workdir/backup.info.exit" should be file
      The stderr should be blank
      The output should include "ERROR:"
      The output should not include "ALTER SYSTEM"
      The output should not include "s3://"
      The output should not include "test-secret"
      The output should not include "test-password"
    End
  End

  Context "Other errors"
    Parameters
      archive 'ERROR 1045 (28000): Access denied' 'archive defer '
      data 'ERROR 1045 (28000): Timeout' 'archive enable data defer '
      archive 'ERROR 40120 (HY000): Timeout' 'archive defer '
      archive 'ERROR 14012 (HY000): Timeout' 'archive defer '
      archive 'ERROR 4012 ERROR 1045: Timeout' 'archive defer '
      archive 'ERROR 1045 ERROR 4012: Timeout' 'archive defer '
      archive 'ConnectionTimeout' 'archive defer '
      archive 'TimeoutException' 'archive defer '
      data 'permission denied' 'archive enable data defer '
      data '' 'archive enable data defer '
    End
    It "fails immediately without logging raw diagnostics for $1 error '$2'"
      When run prepare "$1" 1 "$2"
      The status should equal 1
      The contents of file "$calls" should equal "$3"
      The path "$workdir/backup.info.exit" should be file
      The stderr should be blank
      The output should include "ERROR:"
      The output should not include "test-id"
      The output should not include "test-secret"
      The output should not include "test-password"
      The output should not include "ALTER SYSTEM"
    End
  End
End
