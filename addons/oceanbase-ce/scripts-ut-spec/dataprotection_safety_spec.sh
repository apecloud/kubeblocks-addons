# shellcheck shell=bash

Describe 'OceanBase CE data protection safety'
  # Load only the functions under test, without running the backup or restore job.
  sed -n '/^function saveEndTime()/,/^}/p;/^function closeNoArchivedTenants()/,/^}/p;/^function handle_exit()/,/^}/p' \
    ../dataprotection/backup.sh > "$SHELLSPEC_TMPBASE/ob-backup-functions.sh"
  Include "$SHELLSPEC_TMPBASE/ob-backup-functions.sh"
  sed -n '/^function restoreTenant()/,/^}/p;/^function verifyTenantRestore()/,/^}/p;/^function getRestoreFragment()/,/^}/p' ../dataprotection/restore.sh > "$SHELLSPEC_TMPBASE/ob-restore-functions.sh"
  Include "$SHELLSPEC_TMPBASE/ob-restore-functions.sh"
  # The backup prologue runs up to client detection; the EXIT trap must already be registered there.
  sed -n '1,/^detect_mysql_bin$/p' ../dataprotection/backup.sh > "$SHELLSPEC_TMPBASE/ob-backup-prologue.sh"
  Include ../dataprotection/common-scripts.sh

  setup() {
    spec_dir=$PWD
    tmp_dir=$(mktemp -d) || return 1
    cd "$tmp_dir" || return 1
    noArchivedTenantsFiles=no_archived_tenants.dp
    deferArchiveLogTenantsFiles=defer_archive_tenants.dp
    endTimeInfoFile=kb_end_time.info
    DP_BACKUP_INFO_FILE=backup.info
    OlD_IFS=$IFS
    mysql_cmd=mock_mysql
    fail_tenant=''
    sql_log=mysql.log
    : > "$sql_log"
  }

  cleanup() {
    cd "$spec_dir" || return 1
    rm -rf "$tmp_dir"
  }
  BeforeEach setup
  AfterEach cleanup

  mock_mysql() {
    printf '%s\n' "$@" >> "$sql_log"
    if [[ -n "$fail_tenant" && "$1" == *"TENANT=$fail_tenant" ]]; then
      return 1
    fi
  }

  Describe 'saveEndTime'
    save_three_times() {
      set -e
      saveEndTime "$1" first
      saveEndTime "$2" second
      saveEndTime "$3" third
    }

    Parameters
      300 200 100 first
      300 300 300 first
      100 200 300 third
      200 300 100 second
    End

    It "keeps the maximum SCN and its time for $1, $2, $3 under set -e"
      When run save_three_times "$1" "$2" "$3"
      The status should be success
      The contents of file "$endTimeInfoFile" should equal "{\"minRestoreSCN\":\"300\",\"minRestoreTime\":\"$4\"}"
    End
  End

  Describe 'archive cleanup on exit'
    close_a='ALTER SYSTEM NOARCHIVELOG TENANT=tenant_a'
    close_b='ALTER SYSTEM NOARCHIVELOG TENANT=tenant_b'

    fail_backup() {
      ( set -e; trap handle_exit EXIT; false )
    }

    fail_after_step_7() {
      ( set -e; trap handle_exit EXIT; closeNoArchivedTenants; exit 1 )
    }

    succeed_backup() {
      ( set -e; trap handle_exit EXIT; true )
    }

    It 'tries every tenant on failure even if the first NOARCHIVELOG fails'
      printf '%s\n' tenant_a tenant_b > "$noArchivedTenantsFiles"
      fail_tenant=tenant_a
      When run fail_backup
      The status should equal 1
      The output should include 'failed with exit code 1'
      The contents of file "$sql_log" should equal "$(printf '%s\n' "$close_a" "$close_b")"
      The path "${DP_BACKUP_INFO_FILE}.exit" should be file
      The path "$noArchivedTenantsFiles" should not be exist
    End

    It 'does not repeat step 7 when a later step fails'
      echo tenant_a > "$noArchivedTenantsFiles"
      When run fail_after_step_7
      The status should equal 1
      The output should include 'failed with exit code 1'
      The contents of file "$sql_log" should equal "$close_a"
      The path "${DP_BACKUP_INFO_FILE}.exit" should be file
      The path "$noArchivedTenantsFiles" should not be exist
    End

    It 'leaves the tenant alone and creates no failure marker on success'
      echo tenant_a > "$noArchivedTenantsFiles"
      When run succeed_backup
      The status should be success
      The contents of file "$sql_log" should be blank
      The path "${DP_BACKUP_INFO_FILE}.exit" should not be exist
    End
  End

  Describe 'backup client detection'
    run_backup_without_client() {
      (
        # Same failure as detect_mysql_bin when neither mysql nor obclient exists.
        detect_mysql_bin() {
          echo "ERROR: no mysql-compatible client found (tried mysql, obclient)"
          exit 1
        }
        OB_POD_LIST=ob-0
        DP_TARGET_POD_NAME=ob-0
        . "$SHELLSPEC_TMPBASE/ob-backup-prologue.sh"
      )
    }

    It 'writes the .exit marker when no MySQL client is found'
      When run run_backup_without_client
      The status should equal 1
      The output should include 'no mysql-compatible client found'
      The output should include 'failed with exit code 1'
      The path "${DP_BACKUP_INFO_FILE}.exit" should be file
    End
  End

  Describe 'destination URL'
    setup_destination() {
      provider=AWS
      bucket=test-bucket
      DP_BACKUP_BASE_PATH=/backup/data
      access_key_id=AKIAFAKEACCESSID0001
      secret_access_key=fakeSecretKey0001
    }
    BeforeEach setup_destination

    Describe 'non-AWS storage'
      Parameters
        Minio http://minio.example.com idc '' s3 '&s3_region=idc'
        Minio http://minio.example.com '' fallback s3 '&s3_region=fallback'
        Minio http://minio.example.com idc fallback s3 '&s3_region=idc'
        Minio http://minio.example.com '' '' s3 ''
        Alibaba '' cn-hangzhou '' oss ''
        TencentCOS '' ap-shanghai '' cos ''
      End

      It "builds a $5 URL for $1 with region='$3' and DP_STORAGE_REGION='$4'"
        provider=$1
        endpoint=$2
        region=$3
        DP_STORAGE_REGION=$4
        When call getDestURL data tenant_a
        The output should start with "$5://test-bucket/backup/data/tenant_a/?host="
        The output should end with "&access_key=${secret_access_key}$6"
      End
    End

    It 'requires a region for AWS even with an explicit endpoint'
      endpoint=https://s3.custom.example.com
      region=''
      DP_STORAGE_REGION=''
      When run getDestURL data tenant_a
      The status should equal 1
      The output should equal 'ERROR: s3_region is required for AWS S3 storage'
    End

    Describe 'AWS with a resolvable host'
      Parameters
        'region only' us-west-2 '' '' s3.us-west-2.amazonaws.com us-west-2
        'DP_STORAGE_REGION only' '' ap-southeast-1 '' s3.ap-southeast-1.amazonaws.com ap-southeast-1
        'conflicting regions' us-west-2 eu-central-1 '' s3.us-west-2.amazonaws.com us-west-2
        'explicit endpoint' us-west-2 eu-central-1 https://s3.custom.example.com s3.custom.example.com us-west-2
      End

      It "uses one region for host and s3_region with $1"
        region=$2
        DP_STORAGE_REGION=$3
        endpoint=$4
        When call getDestURL data tenant_a
        The output should start with "s3://test-bucket/backup/data/tenant_a/?host=$5&"
        The output should end with "&s3_region=$6"
      End
    End

    It 'fails without an endpoint or region'
      region=''
      DP_STORAGE_REGION=''
      endpoint=''
      When run getDestURL data tenant_a
      The status should equal 1
      The output should include 'can not get the endpoint for "AWS"'
    End
  End

  Describe 'postReady tenant restore'
    sed -n '/^length=$(json_array_len/,$p' ../dataprotection/restore.sh > "$SHELLSPEC_TMPBASE/ob-restore-loop.sh"
    role_query="SELECT tenant_role, status FROM oceanbase.DBA_OB_TENANTS WHERE tenant_name='tenant_a' AND tenant_type='USER';"
    progress_query="SELECT count(*) FROM oceanbase.CDB_OB_RESTORE_PROGRESS;"
    history_query="SELECT STATUS, RESTORE_TENANT_ID FROM oceanbase.CDB_OB_RESTORE_HISTORY WHERE RESTORE_TENANT_NAME='tenant_a' AND TENANT_ID = 1 ORDER BY START_TIMESTAMP DESC, JOB_ID DESC LIMIT 1;"
    target_query="SELECT tenant_id FROM oceanbase.DBA_OB_TENANTS WHERE tenant_name='tenant_a' AND tenant_type='USER' AND tenant_role IN ('PRIMARY', 'STANDBY') AND status='NORMAL';"
    tenant_a='{"name":"tenant_a","tenantId":"1002","minRestoreSCN":"300","poolList":"pool_a","archivePath":"/archive"}'

    setup_restore() {
      extras="[$tenant_a]"
      progress=0
      system_history=$'SUCCESS\t2002'
      user_history=''
      target_id=2002
      fail_query=''
    }
    BeforeEach setup_restore

    restore_mysql() {
      mock_mysql "$1"
      case "$1" in
        "SELECT tenant_role, status "*)
          if [[ -n "$role" ]]; then printf '%s\t%s\n' "$role" "$tenant_status"; fi
          ;;
        *"ALTER SYSTEM RESTORE "*) : ;;
        *CDB_OB_RESTORE_PROGRESS*)
          # Each query runs in a fresh subshell. Only the first poll can be nonzero.
          if [[ -f polled ]]; then
            echo 0
          else
            touch polled
            echo "$progress"
          fi
          ;;
        *CDB_OB_RESTORE_HISTORY*)
          case "$1" in
            "SELECT TENANT_ID,"*) printf '2002\ttenant_a\tFAIL\tfailed\n' ;;
            *"RESTORE_TENANT_NAME='tenant_b'"*) printf 'FAIL\t2004\n' ;;
            *"TENANT_ID = 1 "*) echo "$system_history" ;;
            *) echo "$user_history" ;;
          esac
          ;;
        "SELECT tenant_id "*) echo "$target_id" ;;
        *) return 1 ;;
      esac
      # Even apparently valid stdout must be ignored on client failure.
      if [[ "$1" == *"$fail_query"* && -n "$fail_query" ]]; then
        echo "private client diagnostic" >&2
        return 2
      fi
    }

    run_restore_loop() {
      set -e
      set +o pipefail
      local role=$1 tenant_status=${2:-RESTORE} TENANT_NAME='' DP_RESTORE_TIME='' tenant_restored_signal=restore.done
      getDestURL() { echo "file:///$1"; }
      sleep() { :; }
      mysql_cmd=restore_mysql
      . "$SHELLSPEC_TMPBASE/ob-restore-loop.sh"
    }

    Describe 'completed tenant'
      Parameters
        PRIMARY
        STANDBY
      End

      It "skips duplicate RESTORE and verification for $1 with NORMAL status"
        When run run_restore_loop "$1" NORMAL
        The status should be success
        The output should include 'skipping RESTORE'
        The contents of file "$sql_log" should equal "$role_query"
      End
    End

    It 'rejects a failed system job after STANDBY with RESTORE status'
      progress=1
      system_history=$'FAIL\t2002'
      When run run_restore_loop STANDBY RESTORE
      The status should equal 1
      The output should include 'ERROR: restore tenant tenant_a failed'
      The output should not include 'INFO: restore data completed'
      The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$progress_query" "$history_query")"
    End

    It 'skips all queries when the restore signal exists'
      touch restore.done
      When run run_restore_loop RESTORE
      The status should be success
      The output should include 'primary cluster has been restored'
      The contents of file "$sql_log" should be blank
    End

    It 'stops before RESTORE when the role query fails without output'
      fail_query=$role_query
      When run run_restore_loop ''
      The status should equal 1
      The output should include 'ERROR: failed to query role for tenant tenant_a'
      The contents of file "$sql_log" should equal "$role_query"
    End

    It 'fails without restoring an unexpected role'
      When run run_restore_loop UNKNOWN NORMAL
      The status should equal 1
      The output should include 'unexpected role'
      The contents of file "$sql_log" should equal "$role_query"
    End

    It 'rejects STANDBY with an unexpected status without resubmitting'
      When run run_restore_loop STANDBY DROPPING
      The status should equal 1
      The output should include 'ERROR:'
      The contents of file "$sql_log" should equal "$role_query"
    End

    It 'rejects a failed latest job even if an older restore succeeded'
      system_history=$'FAIL\t2002'
      When run run_restore_loop RESTORE
      The status should equal 1
      The output should include 'ERROR: restore tenant tenant_a failed'
      The output should not include 'INFO: restore data completed'
      The contents of file restore.dp should include 'ERROR: restore tenant tenant_a failed'
      The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$history_query")"
    End

    Describe 'system restore job'
      Parameters
        'failed' $'FAIL\t2002'
        'missing' ''
      End

      It "rejects a $1 system job even when the tenant subtask succeeded"
        system_history=$2
        user_history=$'SUCCESS\t2002'
        When run run_restore_loop RESTORE
        The status should equal 1
        The output should include 'ERROR: restore tenant tenant_a failed'
        The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$history_query")"
      End
    End

    Describe 'in-flight restore'
      Parameters
        RESTORE RESTORE
        RESTORE NORMAL
        STANDBY RESTORE
        PRIMARY RESTORE
      End

      It "waits for $1 with $2 status and verifies success without resubmitting"
        progress=1
        When run run_restore_loop "$1" "$2"
        The status should be success
        The output should include 'skipping RESTORE command'
        The output should include 'INFO: restore data completed'
        The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$progress_query" "$history_query" "$target_query")"
      End
    End

    Describe 'progress query'
      Parameters
        'failed' 0
        'empty' ''
        'nonnumeric' invalid
        'multiline' $'0\n1'
      End

      It "rejects $1 progress without checking history"
        progress=$2
        if [[ "$1" == failed ]]; then fail_query=$progress_query; fi
        When run run_restore_loop RESTORE
        The status should equal 1
        The output should include 'ERROR: failed to determine restore progress'
        The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query")"
      End
    End

    Describe 'restore history'
      Parameters
        'query failure' $'SUCCESS\t2002'
        'missing row' ''
        'missing tenant ID' SUCCESS
        'invalid tenant ID' $'SUCCESS\tinvalid'
        'multiple rows' $'SUCCESS\t2002\nFAIL\t2002'
      End

      It "rejects $1 for an in-flight restore"
        system_history=$2
        if [[ "$1" == 'query failure' ]]; then fail_query=$history_query; fi
        When run run_restore_loop RESTORE
        The status should equal 1
        The output should include 'ERROR:'
        The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$history_query")"
      End
    End

    Describe 'current USER tenant'
      Parameters
        'query failure' 2002
        'missing or unfinished tenant' ''
        'different tenant ID' 2004
      End

      It "rejects successful history with $1"
        target_id=$2
        if [[ "$1" == 'query failure' ]]; then fail_query=$target_query; fi
        When run run_restore_loop RESTORE
        The status should equal 1
        The output should include 'ERROR:'
        The contents of file "$sql_log" should equal "$(printf '%s\n' "$role_query" "$progress_query" "$history_query" "$target_query")"
      End
    End

    submission_count() { grep -c 'ALTER SYSTEM RESTORE tenant_a FROM' "$sql_log"; }

    It 'stops on a failed submission without waiting or issuing a duplicate RESTORE'
      fail_query='ALTER SYSTEM RESTORE'
      When run run_restore_loop ''
      The status should equal 1
      The output should include 'ERROR: failed to submit restore for tenant tenant_a'
      The contents of file "$sql_log" should not include "$progress_query"
      The result of function submission_count should equal 1
    End

    Describe 'new tenant'
      Parameters
        SUCCESS 0
        FAIL 1
      End

      It "submits once and checks the $1 result"
        system_history="$1"$'\t2002'
        When run run_restore_loop ''
        The status should equal "$2"
        The output should include 'execute restore SQL for tenant tenant_a'
        The contents of file "$sql_log" should start with "$role_query"
        The contents of file "$sql_log" should include "$history_query"
        The result of function submission_count should equal 1
      End
    End

    It 'fails the whole restore when the second tenant fails'
      extras="[$tenant_a,${tenant_a//tenant_a/tenant_b}]"
      When run run_restore_loop RESTORE
      The status should equal 1
      The output should include 'ERROR: restore tenant tenant_b failed'
      The contents of file "$sql_log" should include "$target_query"
      The contents of file "$sql_log" should include "RESTORE_TENANT_NAME='tenant_b'"
      The contents of file "$sql_log" should not include 'ALTER SYSTEM RESTORE'
    End
  End

  Describe 'restoreTenant'
    restore_from_s3() {
      local data_uri archive_uri uri
      data_uri=$(getDestURL data tenant_a)
      archive_uri=$(getDestURL restoreFromArchive tenant_a 1002 /backup/archive)
      # Both URLs must contain the fake credentials for this log check to be meaningful.
      for uri in "$data_uri" "$archive_uri"; do
        [[ "$uri" == *"access_id=$access_key_id"* ]] || return 1
        [[ "$uri" == *"access_key=$secret_access_key"* ]] || return 1
        [[ "$uri" == *"s3_region=us-west-2"* ]] || return 1
      done
      restoreTenant tenant_a "ALTER SYSTEM RESTORE tenant_a FROM '$data_uri,$archive_uri' UNTIL SCN=300"
    }

    It 'logs the tenant without exposing AWS storage credentials'
      provider=AWS
      region=us-west-2
      DP_STORAGE_REGION=us-west-2
      bucket=test-bucket
      endpoint=''
      DP_BACKUP_BASE_PATH=/backup/data
      access_key_id=AKIAFAKEACCESSID0001
      secret_access_key='fakeSecretKey/0001+xyz'
      TENANT_NAME=''
      mysql_cmd=true
      When run restore_from_s3
      The status should be success
      The output should include 'execute restore SQL for tenant tenant_a'
      The output should not include "$access_key_id"
      The output should not include "$secret_access_key"
      The output should not include 'access_id='
      The output should not include 'access_key='
    End
  End
End
