# shellcheck shell=bash

Describe "OceanBase CE backup SQL timeout scope"
  backup_script="../dataprotection/backup.sh"

  count_timeout_prefixed_sql() {
    local statement="$1"
    grep -Ec "SET SESSION ob_query_timeout=1000000000;[[:space:]]*ALTER SYSTEM SET ${statement}" "$backup_script" || true
  }

  It "raises the session timeout for LOG_ARCHIVE_DEST"
    When call count_timeout_prefixed_sql 'LOG_ARCHIVE_DEST='
    The output should eq "1"
  End

  It "does not broaden the timeout change to LOG_ARCHIVE_DEST_STATE"
    When call count_timeout_prefixed_sql "LOG_ARCHIVE_DEST_STATE='ENABLE'"
    The output should eq "0"
  End

  It "does not broaden the timeout change to DATA_BACKUP_DEST"
    When call count_timeout_prefixed_sql 'DATA_BACKUP_DEST='
    The output should eq "0"
  End
End

Describe "OceanBase CE getDestURL storage region"
  Include ../dataprotection/common-scripts.sh

  setup_storage() {
    provider="Minio"
    endpoint="http://minio.example.com:9000"
    bucket="backups"
    DP_BACKUP_BASE_PATH="/base"
    access_key_id="test-id"
    secret_access_key="test-key"
    region=""
    DP_STORAGE_REGION=""
    minio_url="s3://backups/base/tenant/1?host=minio.example.com:9000&access_id=test-id&access_key=test-key"
  }
  BeforeEach 'setup_storage'

  It "includes the configured MinIO region"
    region="idc"
    When call getDestURL data tenant 1
    The output should eq "${minio_url}&s3_region=idc"
  End

  It "falls back to DP_STORAGE_REGION for MinIO"
    DP_STORAGE_REGION="fallback"
    When call getDestURL data tenant 1
    The output should eq "${minio_url}&s3_region=fallback"
  End

  It "prefers the configured MinIO region over DP_STORAGE_REGION"
    region="idc"
    DP_STORAGE_REGION="fallback"
    When call getDestURL data tenant 1
    The output should eq "${minio_url}&s3_region=idc"
  End

  It "omits s3_region for MinIO without a region"
    When call getDestURL data tenant 1
    The output should eq "${minio_url}"
  End

  It "includes the AWS region"
    provider="AWS"
    endpoint="https://s3.us-east-1.amazonaws.com"
    region="us-east-1"
    When call getDestURL data tenant 1
    The output should eq "s3://backups/base/tenant/1?host=s3.us-east-1.amazonaws.com&access_id=test-id&access_key=test-key&s3_region=us-east-1"
  End

  It "rejects AWS without a region"
    provider="AWS"
    endpoint="https://s3.amazonaws.com"
    When run getDestURL data tenant 1
    The status should eq 1
    The output should eq "ERROR: s3_region is required for AWS S3 storage"
  End

  It "omits s3_region for OSS"
    provider="Alibaba"
    endpoint="https://oss-cn-hangzhou.aliyuncs.com"
    region="cn-hangzhou"
    When call getDestURL data tenant 1
    The output should eq "oss://backups/base/tenant/1?host=oss-cn-hangzhou.aliyuncs.com&access_id=test-id&access_key=test-key"
  End

  It "omits s3_region for COS"
    provider="TencentCOS"
    endpoint="https://cos.ap-shanghai.myqcloud.com"
    region="ap-shanghai"
    When call getDestURL data tenant 1
    The output should eq "cos://backups/base/tenant/1?host=cos.ap-shanghai.myqcloud.com&access_id=test-id&access_key=test-key"
  End
End
