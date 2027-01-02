# shellcheck shell=bash

Describe "ProxySQL locking reads"
  check_locking_reads() {
    local writer digest
    writer=$(sed -n 's/^[[:space:]]*match_digest="\(.*\)"/\1/p' ../config/proxysql.tpl | head -1)
    [[ -n "$writer" ]] || return 1
    grep -Fq "(1,1,'$writer',1,1,'CASELESS'),(2,1,'^SELECT',2,1,'CASELESS')" ../scripts/configure-proxysql.sh || return 1
    for digest in 'FOR UPDATE' 'FOR SHARE' 'LOCK IN SHARE MODE' \
                  'FOR UPDATE NOWAIT' 'FOR UPDATE SKIP LOCKED' \
                  'for share nowait' 'FOR SHARE SKIP LOCKED' 'FOR UPDATE OF jobs'; do
      grep -Eiq "$writer" <<< "SELECT id FROM jobs $digest" || return 1
    done
    for digest in 'SELECT id FROM jobs' 'SELECT id FROM jobs WHERE id=?' \
                  'SELECT id FROM jobs FOR UPDATE_COUNT' 'SELECT id FROM jobs FOR SHAREHOLDERS'; do
      if grep -Eiq "$writer" <<< "$digest"; then
        return 1
      fi
    done
    return 0
  }

  It "keeps both writer rules in sync and matches locking SELECT digests only"
    When call check_locking_reads
    The status should be success
  End
End
