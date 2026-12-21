# shellcheck shell=sh

Describe "MySQL PITR backup ActionSet"
  render_pitr() {
    helm dependency build --skip-refresh .. >/dev/null || return
    helm template mysql .. --show-only templates/actionset-pitr.yaml
  }

  It "archives binlogs and expires backups without purging MySQL binary logs"
    When call render_pitr
    The status should be success
    The output should include "wal-g binlog-push"
    The output should include '$(DP_purge_expired_files'
    The output should not include "PURGE_BINLOG"
    The output should not include "PURGE BINARY LOGS"
  End
End
