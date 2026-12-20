# shellcheck shell=bash

Describe "NebulaGraph BR backup"
  setup_backup() {
    tools=$(mktemp -d)
    export DATASAFED_CONF="$tools/conf" DP_BACKUP_INFO_FILE="$tools/info"
    export DP_BACKUP_BASE_PATH=/demo/backup DP_DATASAFED_BIN_PATH="$tools"
    export NEBULA_METAD_SVC=m1:9559,m2:9559
    cat ../dataprotection/br-common.sh ../dataprotection/br-backup.sh > "$tools/backup"
    cat > "$DATASAFED_CONF" <<'CONF'
root = bucket
access_key_id = test-id
secret_access_key = test secret
CONF
    cat > "$tools/br" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "$0.args"
if [ -n "$br_status" ]; then echo "S3 error for test-id and test secret" >&2; fi
exit "${br_status:-0}"
STUB
    cat > "$tools/datasafed" <<'STUB'
#!/bin/sh
[ "$*" = "stat /" ] && [ "$DATASAFED_BACKEND_BASE_PATH" = "$DP_BACKUP_BASE_PATH" ] || exit 1
echo "TotalSize: 1234"
STUB
    ln -s /usr/bin/true "$tools/sync"
    chmod +x "$tools/br" "$tools/datasafed"
  }

  cleanup_backup() {
    rm -rf "$tools"
  }

  run_backup() {
    PATH="$tools:$PATH" "$SHELLSPEC_SHELL" "$tools/backup"
  }

  Before "setup_backup"
  After "cleanup_backup"

  It "omits empty options, preserves argument boundaries and records TotalSize"
    printf 'other_endpoint = ignored\n  endpoint =   \nendpoint = ignored\nregion =\n' >> "$DATASAFED_CONF"
    When call run_backup
    The status should be success
    The contents of file "$tools/br.args" should eq $'backup\nfull\n--meta\nm1:9559\n--storage\ns3://bucket/demo/backup\n--s3.access_key\ntest-id\n--s3.secret_key\ntest secret'
    The contents of file "$DP_BACKUP_INFO_FILE" should eq '{"totalSize":"1234"}'
    The file "$DP_BACKUP_INFO_FILE.exit" should not be exist
  End

  It "uses the first trimmed values and the same MinIO path handling as restore"
    export DP_BACKUP_BASE_PATH=demo/backup
    printf 'provider=Minio\nendpoint = https://store/path  \nregion = us-east-1  \nregion = ignored\n' >> "$DATASAFED_CONF"
    When call run_backup
    The status should be success
    The contents of file "$tools/br.args" should include "s3://bucket/demo/backup"
    The contents of file "$tools/br.args" should end with $'--s3.endpoint\nhttps://store:443/path\n--s3.region\nus-east-1'
  End

  It "reports missing metad addresses to the sync container without running BR"
    unset NEBULA_METAD_SVC
    When call run_backup
    The status should eq 1
    The stderr should include "NEBULA_METAD_SVC"
    The output should include "failed with exit code"
    The file "$tools/br.args" should not be exist
    The file "$DP_BACKUP_INFO_FILE.exit" should be exist
  End

  It "preserves the failure marker when BR fails"
    export br_status=2
    When call run_backup
    The status should eq 1
    The output should include "failed with exit code 2"
    The output should not include "test-id"
    The output should not include "test secret"
    The file "$DP_BACKUP_INFO_FILE.exit" should be exist
    The file "$DP_BACKUP_INFO_FILE" should not be exist
  End
End
