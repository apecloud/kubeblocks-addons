# shellcheck shell=bash

Describe 'OceanBase CE backup and restore'
  Include ../dataprotection/common-scripts.sh

  # status_extras is marshaled by KubeBlocks with sorted keys and string values.
  extras='[{"archivePath":"/backup/a/archive","minRestoreSCN":"1780000000123456789","name":"tenant_a","poolList":"pool_a,pool_b","tenantId":"1002"},{"archivePath":"/backup/b/archive","minRestoreSCN":"1780000000123456790","name":"tenant_b","poolList":"pool_c","tenantId":"1004"}]'

  It 'counts both tenants in status_extras'
    When call json_array_len "$extras"
    The output should equal 2
  End

  Describe 'json_array_get'
    Parameters
      0 name tenant_a
      0 tenantId 1002
      0 minRestoreSCN 1780000000123456789
      0 poolList pool_a,pool_b
      0 archivePath /backup/a/archive
      1 name tenant_b
      1 tenantId 1004
      1 minRestoreSCN 1780000000123456790
      1 poolList pool_c
      1 archivePath /backup/b/archive
    End

    It "reads $2 from status_extras tenant $1"
      When call json_array_get "$1" "$2" "$extras"
      The output should equal "$3"
    End
  End

  It 'reads the full minRestoreSCN from kb_end_time.info'
    When call json_get minRestoreSCN '{"minRestoreSCN":"1780000000123456790","minRestoreTime":"2026-05-28 20:26:40.123456"}'
    The output should equal 1780000000123456790
  End

  Describe 'detect_mysql_bin'
    setup_clients() {
      OB_MYSQL_BIN=""
      unset -f mysql obclient
      bin_dir=$(mktemp -d)
      ln -s /bin/sh "$bin_dir/obclient"
    }
    cleanup_clients() {
      rm -rf "$bin_dir"
    }
    detect_client() {
      PATH="$bin_dir" detect_mysql_bin
    }
    BeforeEach 'setup_clients'
    AfterEach 'cleanup_clients'

    It 'prefers mysql when both clients are on PATH'
      ln -s /bin/sh "$bin_dir/mysql"
      When call detect_client
      The variable OB_MYSQL_BIN should equal mysql
    End

    It 'uses obclient when mysql is unavailable'
      Skip if 'the host provides /usr/bin/mysql' test -e /usr/bin/mysql
      When call detect_client
      The variable OB_MYSQL_BIN should equal obclient
    End
  End
End

Describe 'OceanBase CE mysql connections'
  OB_SERVICE_PORT=2881
  OB_ROOT_PASSWD='testpwd'
  OB_MYSQL_BIN=""
  mysql() {
    printf '<%s>' "$@"
    printf '\n'
  }
  Include ../scripts/sql.sh

  It 'conn_local passes the password and query to mysql'
    When call conn_local 'SELECT 1'
    The line 2 of stdout should equal '<-h127.0.0.1><-uroot><-P2881><-A><-ptestpwd><-e><SELECT 1>'
  End

  It 'selects oceanbase in conn_local_obdb'
    When call conn_local_obdb 'SELECT 2'
    The output should equal '<-h127.0.0.1><-uroot><-P2881><-A><-ptestpwd><-Doceanbase><-e><SELECT 2>'
  End

  It 'selects oceanbase and batch mode in conn_remote_batch'
    When call conn_remote_batch 'ob-1' 'SELECT 3'
    The output should equal '<-hob-1><-uroot><-P2881><-A><-ptestpwd><-Doceanbase><-B><-e><SELECT 3>'
  End
End
