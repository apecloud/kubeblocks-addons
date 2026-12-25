# shellcheck shell=bash

Describe 'OceanBase CE data protection safety'
  # Load only the functions under test, without running the backup or restore job.
  sed -n '/^function saveEndTime()/,/^}/p;/^function closeNoArchivedTenants()/,/^}/p;/^function handle_exit()/,/^}/p' \
    ../dataprotection/backup.sh > "$SHELLSPEC_TMPBASE/ob-backup-functions.sh"
  Include "$SHELLSPEC_TMPBASE/ob-backup-functions.sh"
  sed -n '/^function restoreTenant()/,/^}/p;/^function getRestoreFragment()/,/^}/p' ../dataprotection/restore.sh > "$SHELLSPEC_TMPBASE/ob-restore-functions.sh"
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

  Describe 'AWS S3 destination URL'
    setup_aws() {
      provider=AWS
      bucket=test-bucket
      DP_BACKUP_BASE_PATH=/backup/data
      access_key_id=AKIAFAKEACCESSID0001
      secret_access_key=fakeSecretKey0001
    }
    BeforeEach setup_aws

    Describe 'with a resolvable host'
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
    sed -n '/^length=$(json_array_len/,/^done$/p' ../dataprotection/restore.sh > "$SHELLSPEC_TMPBASE/ob-restore-loop.sh"
    role_query="SELECT tenant_role FROM oceanbase.DBA_OB_TENANTS WHERE tenant_name='tenant_a' AND tenant_type='USER';"

    run_restore_loop() {
      set -e
      set +o pipefail
      local role=$1 query_status=${2:-0} TENANT_NAME='' DP_RESTORE_TIME='' tenant_restored_signal=restore.done
      local extras='[{"name":"tenant_a","tenantId":"1002","minRestoreSCN":"300","poolList":"pool_a","archivePath":"/archive"}]'
      getDestURL() { echo "file:///$1"; }
      mysql_cmd=restore_mysql
      restore_mysql() {
        mock_mysql "$1"
        if [[ "$1" == "$role_query" ]]; then
          if [[ "$query_status" != 0 ]]; then
            return "$query_status"
          fi
          echo "$role"
        fi
      }
      . "$SHELLSPEC_TMPBASE/ob-restore-loop.sh"
    }

    Describe 'existing tenant'
      Parameters
        PRIMARY
        STANDBY
        RESTORE
      End

      It "skips duplicate RESTORE for $1"
        When run run_restore_loop "$1"
        The status should be success
        The output should include 'skipping RESTORE'
        The contents of file "$sql_log" should equal "$role_query"
      End
    End

    It 'stops before RESTORE when the role query fails without output'
      When run run_restore_loop '' 2
      The status should equal 1
      The output should include 'ERROR: failed to query role for tenant tenant_a'
      The contents of file "$sql_log" should equal "$role_query"
    End

    It 'fails without restoring an unexpected role'
      When run run_restore_loop UNKNOWN
      The status should equal 1
      The output should include "unexpected role 'UNKNOWN'"
      The contents of file "$sql_log" should equal "$role_query"
    End

    It 'restores a missing tenant after checking its role'
      When run run_restore_loop ''
      The status should be success
      The output should include 'execute restore SQL for tenant tenant_a'
      The contents of file "$sql_log" should start with "$role_query"
      The contents of file "$sql_log" should include 'ALTER SYSTEM RESTORE tenant_a FROM'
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
