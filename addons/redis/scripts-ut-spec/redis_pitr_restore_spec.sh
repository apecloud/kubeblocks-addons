# shellcheck shell=bash

Describe "Redis PITR AOF truncation"
  Include ../dataprotection/common-scripts.sh

  setup() {
    work=$(mktemp -d)
    DATA_DIR="$work/data"
    export DP_RESTORE_TIME="@110"
    backup="100.1.dir/"
    dir="$work/appendonlydir"
    mkdir -p "$dir"
    incr="$dir/appendonly.aof.1.incr.aof"
    printf '%s\n' 'file appendonly.aof.1.incr.aof seq 1 type i' \
      'file appendonly.aof.1.base.aof seq 1 type b' > "$dir/appendonly.aof.manifest"
    printf '#TS:100\r\n*1\r\n$4\r\nPING\r\n' > "$dir/appendonly.aof.1.base.aof"
    printf '#TS:110\r\n*3\r\n$3\r\nSET\r\n$1\r\na\r\n$3\r\na\0b\r\n' > "$work/expected"
    cp "$work/expected" "$incr"
    printf '#TS:120\r\n*1\r\n$4\r\nPING\r\n' >> "$incr"
  }
  Before 'setup'
  cleanup() { rm -rf "$work"; }
  After 'cleanup'

  datasafed() {
    case "$1:$2" in
      list:/) echo "$backup" ;;
      list:-r) (cd "$work" && find "${dir##*/}" -type f -printf "$backup%p\n") ;;
      pull:-d) tar -cf - -C "$work" "${dir##*/}" ;;
      pull:*)
        mkdir -p "${3%/*}"
        cp "$dir/${2##*/}" "$3"
        ;;
    esac
  }
  restore() { source ../dataprotection/pitr-restore.sh; }

  check_bytes() {
    (restore) || return 1
    cmp "$work/expected" "$DATA_DIR/${incr#"$work"/}"
  }

  check_retry() {
    mkdir -p "$DATA_DIR"
    touch "$DATA_DIR/.kb-data-protection"
    cp -r "$dir" "$DATA_DIR/old"
    check_bytes || return 1
    cmp "$incr" "$DATA_DIR/old/${incr##*/}"
  }

  missing_timestamp_support() {
    ! redis-check-aof 2>&1 | grep -q -- '--truncate-to-timestamp'
  }

  Context "with Redis 7 or later"
    Skip if "requires redis-check-aof with timestamp support" missing_timestamp_support

    It "keeps a NUL at the cutoff and drops the later command"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
    End

    It "ignores a previous backup with the same sequence on a directory retry"
      When run check_retry
      The status should be success
      The output should include "Restore complete."
    End

    It "ignores a previous backup with the same sequence on an archive retry"
      backup="100.1.tar.zst"
      When run check_retry
      The status should be success
      The output should include "Restore complete."
    End

    It "does not use an old manifest to identify a newly downloaded increment"
      mkdir -p "$DATA_DIR/appendonlydir"
      touch "$DATA_DIR/.kb-data-protection"
      mv "$dir/appendonly.aof.manifest" "$DATA_DIR/appendonlydir/"
      When run restore
      The status should be failure
      The output should not include "Restore complete."
      The file "$DATA_DIR/.kb-data-protection" should be exist
    End

    It "supports a hidden appenddirname and appendfilename"
      mv "$dir" "$work/.aof"
      dir="$work/.aof"
      for file in "$dir"/appendonly.aof.*; do
        mv "$file" "$dir/.custom.${file##*appendonly.aof.}"
      done
      sed -i 's/appendonly\.aof/.custom/g' "$dir/.custom.manifest"
      incr="$dir/.custom.1.incr.aof"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
    End

    It "ignores timestamp-like lines in a bulk string"
      printf '#TS:105\r\n*3\r\n$3\r\nSET\r\n$1\r\na\r\n$13\r\nx\r\n#TS:999\r\ny\r\n' > "$work/expected"
      cp "$work/expected" "$incr"
      printf '#TS:120\r\n*1\r\n$4\r\nPING\r\n' >> "$incr"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
    End

    It "keeps only the base when the first timestamp is past the cutoff"
      DP_RESTORE_TIME="@105"
      : > "$work/expected"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
      The file "$DATA_DIR/appendonlydir/appendonly.aof.1.base.aof" should not be empty file
    End

    It "leaves the incremental file unchanged after the last timestamp"
      DP_RESTORE_TIME="@130"
      cp "$incr" "$work/expected"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
    End

    It "accepts an empty incremental file"
      : > "$incr"
      : > "$work/expected"
      When run check_bytes
      The status should be success
      The output should include "Restore complete."
    End

    It "rejects a corrupt command before the cutoff"
      printf '#TS:105\r\n*1\r\n$4\r\nx' > "$incr"
      When run restore
      The status should be failure
      The output should not include "Restore complete."
    End

    It "propagates final manifest validation failure even in a conditional restore"
      printf '#TS:100\r\n*1\r\n$4\r\nx' > "$dir/appendonly.aof.1.base.aof"
      When run check_bytes
      The status should be failure
      The output should not include "Restore complete."
      The file "$DATA_DIR/.kb-data-protection" should be exist
      Assert cmp "$work/expected" "$DATA_DIR/appendonlydir/appendonly.aof.1.incr.aof"
    End

    It "does not report success when the manifest omits the truncated file"
      printf 'file appendonly.aof.1.base.aof seq 1 type b\n' > "$dir/appendonly.aof.manifest"
      When run restore
      The status should be failure
      The output should not include "Restore complete."
    End
  End

  It "does not report success if the truncation tool fails"
    redis-check-aof() { return 1; }
    When run restore
    The status should be failure
    The output should not include "Restore complete."
    The file "$DATA_DIR/.kb-data-protection" should be exist
  End
End
