# shellcheck shell=bash
# Tests the PITR restore path: the generated restore_command must be
# replayable (cp, not mv — a mid-recovery restart re-requests consumed
# segments), and fetch-wal-log's stop condition must compare epochs
# numerically. The prepareData script runs top-level, so tests execute the
# same concatenation the ActionSet builds (set -e + common + fetch + restore).

Describe "dataprotection PITR restore"

  setup() {
    tmpdir=$(mktemp -d -t pg-pitr-restore-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CALL_LOG="${tmpdir}/calls.log"
    : > "${CALL_LOG}"

    DATA_DIR="${tmpdir}/pgdata/data"
    PITR_DIR="${tmpdir}/pitr"
    CONF_DIR="${tmpdir}/conf"
    RESTORE_SCRIPT_DIR="${tmpdir}/kb_restore"
    DP_RESTORE_TIME="2026-01-01 00:00:00"
    DP_RESTORE_TIMESTAMP="1767225600"
    DP_BACKUP_BASE_PATH="/backup"
    DP_DATASAFED_BIN_PATH="${bindir}"
    export PATH CALL_LOG DATA_DIR PITR_DIR CONF_DIR RESTORE_SCRIPT_DIR \
      DP_RESTORE_TIME DP_RESTORE_TIMESTAMP DP_BACKUP_BASE_PATH DP_DATASAFED_BIN_PATH
    unset DATASAFED_LIST_ROOT DATASAFED_LIST_DIR DATASAFED_LIST_DIR_20260816 \
      DATASAFED_LIST_DIR_20260817 DATASAFED_LIST_FAIL_PATH DATASAFED_TRUNCATE_AFTER \
      PG_WALDUMP_EARLY_OBJECT 2>/dev/null || true

    write_stubs
    build_concat
  }

  cleanup() {
    rm -rf "${tmpdir}"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  write_stubs() {
    cat > "${bindir}/datasafed" <<'EOF'
#!/bin/sh
printf 'datasafed %s\n' "$*" >> "${CALL_LOG}"
case "$1" in
  list)
    if [ "$2" = "/" ]; then
      printf '%s\n' "${DATASAFED_LIST_ROOT:-}"
    else
      [ "$2" != "${DATASAFED_LIST_FAIL_PATH:-}" ] || exit 43
      case "$2" in
        20260816/) printf '%s\n' "${DATASAFED_LIST_DIR_20260816:-${DATASAFED_LIST_DIR:-}}" ;;
        20260817/) printf '%s\n' "${DATASAFED_LIST_DIR_20260817:-${DATASAFED_LIST_DIR:-}}" ;;
        *) printf '%s\n' "${DATASAFED_LIST_DIR:-}" ;;
      esac
    fi
    ;;
  pull)
    # last arg is the destination file
    for arg; do dest="$arg"; done
    echo "wal-bytes" > "$dest" || exit 1
    if [ "${dest##*/}" = "${DATASAFED_TRUNCATE_AFTER:-}" ]; then
      for idx in "${PITR_DIR}"/.wal-index.*; do
        [ -f "$idx" ] || continue
        grep -q '^000000010000000000000003[[:space:]]' "$idx" || continue
        : > "$idx" || exit 1
        printf 'truncated index after pulling %s\n' "${dest##*/}" >> "${CALL_LOG}"
      done
    fi
    ;;
esac
EOF
    cat > "${bindir}/pg_waldump" <<'EOF'
#!/bin/sh
printf 'pg_waldump %s\n' "${1##*/}" >> "${CALL_LOG}"
if [ "${1##*/}" = "${PG_WALDUMP_EARLY_OBJECT:-}" ]; then
  echo "rmgr: Transaction desc: COMMIT 2001-01-01 00:00:00; inval msgs"
else
  echo "rmgr: Transaction desc: COMMIT 2026-01-01 00:00:00 UTC; inval msgs"
fi
EOF
    # minimal GNU `date -d` emulation with canned epochs; the pair is chosen
    # so the 9-digit restore_time vs 10-digit commit epoch discriminates a
    # lexicographic comparison from a numeric one
    cat > "${bindir}/date" <<'EOF'
#!/bin/sh
if [ "$1" = "-d" ]; then
  arg=$2; shift 2; fmt=${1:-+%s}
  case "$arg" in
    @*) secs=${arg#@} ;;
    "2001-01-01 00:00:00") secs=978307200 ;;
    *2026*) secs=1767225600 ;;
    *) secs=0 ;;
  esac
  case "$fmt" in
    "+%s") echo "$secs" ;;
    *) echo "2026-01-01 00:00:00+00:00" ;;
  esac
else
  exec /bin/date "$@"
fi
EOF
    chmod +x "${bindir}/datasafed" "${bindir}/pg_waldump" "${bindir}/date"
    # the script uses GNU-isms (`ls -I`, `chmod MODE -R`); on BSD hosts route
    # these to coreutils g-variants so local runs match CI behavior
    if ! ls -I x / >/dev/null 2>&1 && command -v gls >/dev/null 2>&1; then
      ln -s "$(command -v gls)" "${bindir}/ls"
      ln -s "$(command -v gchmod)" "${bindir}/chmod"
    fi
  }

  # the same concatenation actionset-postgresql-pitr.yaml builds for prepareData
  build_concat() {
    concat="${tmpdir}/restore-concat.sh"
    {
      echo "set -e"
      cat ../dataprotection/common-scripts.sh; echo
      cat ../dataprotection/postgresql-fetch-wal-log.sh; echo
      cat ../dataprotection/postgresql-pitr-restore.sh; echo
    } > "${concat}"
  }

  first_pulled_archive() {
    awk '/^datasafed pull / { print $5; exit }' "${CALL_LOG}"
  }

  call_log() {
    cat "${CALL_LOG}"
  }

  Describe "prepareData script (concatenated form)"
    It "generates a replayable cp restore_command and stages the data dir"
      mkdir -p "${DATA_DIR}/pg_wal"
      echo x > "${DATA_DIR}/pg_wal/000000010000000000000001"
      When run bash "${concat}"
      The status should eq 0
      The output should include "done."
      The path "${CONF_DIR}/recovery.conf" should be exist
      The contents of file "${CONF_DIR}/recovery.conf" should include "restore_command='cp ${PITR_DIR}/%f %p'"
      The contents of file "${CONF_DIR}/recovery.conf" should not include "mv "
      The path "${DATA_DIR}.old" should be exist
      The path "${RESTORE_SCRIPT_DIR}/kb_restore.sh" should be exist
    End

    It "retries idempotently when a previous run already staged the data dir"
      mkdir -p "${DATA_DIR}.old/pg_wal"
      echo x > "${DATA_DIR}.old/pg_wal/000000010000000000000001"
      When run bash "${concat}"
      The status should eq 0
      The output should include "done."
      The path "${DATA_DIR}" should not be exist
      The path "${DATA_DIR}.old" should be exist
      The path "${CONF_DIR}/recovery.conf" should be exist
    End

    It "aborts before staging the data directory if the WAL index is truncated during a pull"
      mkdir -p "${DATA_DIR}/pg_wal"
      echo x > "${DATA_DIR}/pg_wal/000000010000000000000001"
      export DATASAFED_LIST_ROOT="waldir/"
      export DATASAFED_LIST_DIR="000000010000000000000002.zst
000000010000000000000003.zst"
      export PG_WALDUMP_EARLY_OBJECT="000000010000000000000002"
      export DATASAFED_TRUNCATE_AFTER="000000010000000000000002"
      When run bash "${concat}"
      The result of function call_log should include "truncated index after pulling 000000010000000000000002"
      The path "${PITR_DIR}/000000010000000000000002" should be exist
      The result of function call_log should not include "datasafed pull -d zstd 000000010000000000000003.zst"
      The status should be failure
      The output should include "ERROR: incomplete WAL archive index"
      The output should not include "done."
      The path "${DATA_DIR}/pg_wal/000000010000000000000001" should be exist
      The path "${DATA_DIR}.old" should not be exist
      The path "${CONF_DIR}/recovery.conf" should not be exist
    End

    It "continues preparation after the target WAL is found before another archive directory"
      mkdir -p "${DATA_DIR}/pg_wal"
      echo x > "${DATA_DIR}/pg_wal/000000010000000000000001"
      export DATASAFED_LIST_ROOT="waldir-one/ waldir-two/"
      export DATASAFED_LIST_DIR="000000010000000000000002.zst"
      DP_RESTORE_TIME="2001-01-01 00:00:00"
      export DP_RESTORE_TIME
      When run bash "${concat}"
      The status should eq 0
      The output should include "exit when reaching the target time log."
      The output should include "done."
      The path "${CONF_DIR}/recovery.conf" should be exist
      The path "${DATA_DIR}.old" should be exist
    End
  End

  Describe "fetch-wal-log()"
    Include ../dataprotection/common-scripts.sh
    Include ../dataprotection/postgresql-fetch-wal-log.sh

    It "fetches late-uploaded older WAL across dates before applying the time cutoff"
      export DATASAFED_LIST_ROOT="20260816/
20260817/"
      export DATASAFED_LIST_DIR_20260816="20260816/000000010000000000000003.zst
20260816/000000010000000000000004.zst"
      export DATASAFED_LIST_DIR_20260817="20260817/000000010000000000000002.zst"
      export PG_WALDUMP_EARLY_OBJECT="000000010000000000000002"
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000002" "2001-01-01 00:00:00" true
      The status should eq 0
      The output should include "PITR: true"
      The result of function first_pulled_archive should eq "20260817/000000010000000000000002.zst"
      The path "${tmpdir}/dest/000000010000000000000002" should be exist
      The path "${tmpdir}/dest/000000010000000000000003" should be exist
      The path "${tmpdir}/dest/000000010000000000000004" should not be exist
    End

    It "keeps history and later timelines after a cutoff on the first timeline"
      export DATASAFED_LIST_ROOT="20260816/
20260817/"
      export DATASAFED_LIST_DIR_20260816="20260816/000000010000000000000002.zst"
      export DATASAFED_LIST_DIR_20260817="20260817/00000002.history.zst
20260817/000000020000000000000002.zst"
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000002" "2001-01-01 00:00:00" true
      The status should eq 0
      The output should include "PITR: true"
      The path "${tmpdir}/dest/00000002.history" should be exist
      The result of function call_log should not include "pg_waldump 00000002.history"
      The path "${tmpdir}/dest/000000010000000000000002" should be exist
      The path "${tmpdir}/dest/000000020000000000000002" should be exist
    End

    It "deduplicates WAL uploaded under multiple dates"
      export DATASAFED_LIST_ROOT="20260817/
20260816/"
      export DATASAFED_LIST_DIR_20260816="20260816/000000010000000000000002.zst"
      export DATASAFED_LIST_DIR_20260817="20260817/000000010000000000000002.zst"
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000002" "2026-01-01 00:00:00" true
      The status should eq 0
      The output should include "PITR: true"
      The result of function call_log should include "datasafed pull -d zstd 20260816/"
      The result of function call_log should not include "datasafed pull -d zstd 20260817/"
    End

    It "reports later-directory query errors even if an earlier WAL passes the target"
      export DATASAFED_LIST_ROOT="20260816/
20260817/"
      export DATASAFED_LIST_DIR_20260816="20260816/000000010000000000000003.zst"
      export DATASAFED_LIST_FAIL_PATH="20260817/"
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000002" "2001-01-01 00:00:00" true
      The status should be failure
      The output should include "PITR: true"
      The result of function call_log should not include "datasafed pull"
    End

    It "keeps non-PITR fetches on the starting timeline"
      export DATASAFED_LIST_ROOT="20260816/"
      export DATASAFED_LIST_DIR="000000010000000000000002.zst
00000002.history.zst
000000020000000000000002.zst"
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000002" "2026-01-01 00:00:00" false
      The status should eq 0
      The output should include "PITR: false"
      The path "${tmpdir}/dest/000000010000000000000002" should be exist
      The path "${tmpdir}/dest/00000002.history" should not be exist
      The path "${tmpdir}/dest/000000020000000000000002" should not be exist
    End

    It "stops at the target time with numeric epoch comparison (9-digit vs 10-digit)"
      export DATASAFED_LIST_ROOT="waldir/"
      export DATASAFED_LIST_DIR="000000010000000000000002.zst"
      # restore_time 2001 -> 978307200 (9 digits); commit epoch 2026 ->
      # 1767225600 (10 digits). Lexicographic '>' says 1... < 9... and keeps
      # fetching; numeric -gt stops. This example fails on the old code.
      When call fetch-wal-log "${tmpdir}/dest" "000000010000000000000001" "2001-01-01 00:00:00" true
      The output should include "exit when reaching the target time log."
    End
  End
End
