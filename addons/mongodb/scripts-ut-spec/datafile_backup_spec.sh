# shellcheck shell=bash

Describe "MongoDB datafile backup"

  run_datafile_backup() {
    local tar_rc="$1"
    local push_rc="$2"
    local temp_dir rc

    temp_dir=$(mktemp -d)
    mkdir -p "$temp_dir/bin" "$temp_dir/data"
    cat > "$temp_dir/bin/tar" <<EOF
#!/bin/bash
echo archive
exit $tar_rc
EOF
    cat > "$temp_dir/bin/datasafed" <<EOF
#!/bin/bash
case "\$1" in
  push) cat >/dev/null; exit $push_rc ;;
  stat) echo "TotalSize: 7" ;;
esac
EOF
    chmod +x "$temp_dir/bin/tar" "$temp_dir/bin/datasafed"
    {
      cat ../dataprotection/backup-info-collector.sh
      echo 'get_current_time() { echo "2026-01-01T00:00:00Z"; }'
      cat ../dataprotection/datafile-backup.sh
    } > "$temp_dir/backup.sh"

    PATH="$temp_dir/bin:$PATH" DATA_DIR="$temp_dir/data" DP_BACKUP_NAME="backup" \
      DP_BACKUP_INFO_FILE="$temp_dir/backup.info" bash "$temp_dir/backup.sh" >/dev/null
    rc=$?
    [ -f "$temp_dir/backup.info" ] && echo "info=$(cat "$temp_dir/backup.info")"
    [ -f "$temp_dir/backup.info.exit" ] && echo "exit file created"
    rm -rf "$temp_dir"
    return "$rc"
  }

  It "saves the backup info after a successful upload"
    When call run_datafile_backup 0 0
    The status should be success
    The output should eq 'info={"totalSize":"7","timeRange":{"start":"2026-01-01T00:00:00Z","end":"2026-01-01T00:00:00Z"}}'
  End

  It "tolerates files that change while tar reads them"
    When call run_datafile_backup 1 0
    The status should be success
    The output should include '"totalSize":"7"'
  End

  It "fails when the upload fails"
    When call run_datafile_backup 0 7
    The status should be failure
    The output should eq "exit file created"
  End

  It "fails when tar fails"
    When call run_datafile_backup 2 0
    The status should be failure
    The output should eq "exit file created"
  End
End
