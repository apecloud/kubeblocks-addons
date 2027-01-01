# shellcheck shell=sh
Describe "MariaDB physical backup exit handling"
  manifest="${SHELLSPEC_TMPBASE:?}/mariadb-backup-exit.yaml"
  render_chart() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" -s templates/actionset.yaml > "$manifest"
  }
  BeforeAll render_chart

  backup_entry() {
    awk '
      /^    backupData:$/ { backup = 1 }
      /^  restore:$/ { exit }
      backup && /^          set -eo pipefail;$/ {
        print
        if (getline > 0 && /^          trap .* EXIT$/) { print; found = 1 }
        exit
      }
      END { if (!found) exit 1 }
    ' "$manifest"
  }

  It "registers the failure trap immediately after enabling pipefail"
    When call backup_entry
    The status should be success
    The line 2 should equal "          trap 'rc=\$?; if [ \"\$rc\" -ne 0 ]; then touch \"\${DP_BACKUP_INFO_FILE}.exit\"; fi; exit \"\$rc\"' EXIT"
  End

  It "keeps prepareData independent of backup signals"
    When run sed -n '/^    prepareData:$/,$p' "$manifest"
    The output should include "prepareData:"
    The output should not include 'DP_BACKUP_INFO_FILE'
    The output should not include '.exit'
    The output should not include 'trap '
  End

  run_backup() {
    entry=$(backup_entry) || return 1
    DP_BACKUP_INFO_FILE="$info" bash -c "$entry
$1"
  }

  It "signals a direct failure and preserves its status and stderr"
    info="$SHELLSPEC_TMPBASE/direct.info"
    When run run_backup 'echo "boom" >&2; exit 42'
    The status should equal 42
    The stderr should include "boom"
    The path "$info.exit" should be file
    The path "$info" should not be exist
  End

  It "signals a failure upstream of a successful pipe consumer"
    info="$SHELLSPEC_TMPBASE/pipe.info"
    When run run_backup '(echo "pipe-err" >&2; exit 7) | cat >/dev/null'
    The status should equal 7
    The stderr should include "pipe-err"
    The path "$info.exit" should be file
    The path "$info" should not be exist
  End

  It "keeps only backup metadata on success"
    info="$SHELLSPEC_TMPBASE/success.info"
    When run run_backup 'echo "{\"totalSize\":\"123\"}" > "${DP_BACKUP_INFO_FILE}"'
    The status should equal 0
    The path "$info" should be file
    The path "$info.exit" should not be exist
  End

  select_datadir() {
    local mount="$SHELLSPEC_TMPBASE/$1"
    mkdir -p "$mount/mysql"
    if [ "$1" = layered ]; then mkdir -p "$mount/data/mysql"; fi
    DATA_MOUNT="$mount" DATA_DIR="$mount/data" bash -c "
      $(sed -n '/^          set -eo pipefail;/,/^          BACKUP_DB_USER=/p' "$manifest" | sed '/^          BACKUP_DB_USER=/,$d')
      echo \"\$DATA_DIR\""
  }

  It "prefers data/mysql even when a legacy mysql directory exists"
    When call select_datadir layered
    The output should equal "$SHELLSPEC_TMPBASE/layered/data"
  End

  It "can still back up a legacy flat volume"
    When call select_datadir legacy
    The output should equal "$SHELLSPEC_TMPBASE/legacy"
  End
End
