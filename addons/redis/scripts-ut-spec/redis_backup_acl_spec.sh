# shellcheck shell=bash

Describe 'Redis Cluster backup and restore of users.acl'
  setup() {
    tmp_dir=$(mktemp -d)
    export DATA_DIR="$tmp_dir/data" DP_BACKUP_BASE_PATH="$tmp_dir/remote/shard"
    export DP_BACKUP_INFO_FILE="$tmp_dir/info" DP_BACKUP_NAME=backup
    export DP_DATASAFED_BIN_PATH="$tmp_dir/bin" MODE=cluster
    export DP_DB_HOST=localhost DP_DB_PORT=6379 DP_DB_PASSWORD='' REDIS_CLI_TLS_CMD=''
    export PATH="$DP_DATASAFED_BIN_PATH:$PATH"
    unset SERVICE_VERSION
    mkdir -p "$DATA_DIR" "$DP_BACKUP_BASE_PATH" "$DP_DATASAFED_BIN_PATH"
    remote_acl="$DP_BACKUP_BASE_PATH/users.acl"
    printf '\n' > "$tmp_dir/placeholder"

    cat > "$DP_DATASAFED_BIN_PATH/datasafed" <<'EOF'
#!/usr/bin/env bash
remote=$DATASAFED_BACKEND_BASE_PATH
case "$1" in
  push)
    shift
    if [ "$1" = "-z" ]; then shift 2; fi
    if [ "$1" = "-" ]; then
      cat > "$remote/$2"
    else
      [ -f "$1" ] || exit 1
      cp "$1" "$remote/$2"
    fi
    ;;
  pull)
    [ -f "$remote/$2" ] || exit 1
    cp "$remote/$2" "$3"
    ;;
  stat) echo 'TotalSize: 42' ;;
  *) exit 1 ;;
esac
EOF
    cat > "$DP_DATASAFED_BIN_PATH/redis-cli" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *LASTSAVE) echo 1 ;;
  *BGSAVE) echo OK ;;
  *'INFO persistence') printf 'rdb_bgsave_in_progress:0\nrdb_last_bgsave_status:ok\n' ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$DP_DATASAFED_BIN_PATH/datasafed" "$DP_DATASAFED_BIN_PATH/redis-cli"
  }

  cleanup() {
    rm -rf "$tmp_dir"
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  Describe 'backup.sh'
    prepare_data() {
      touch "$DATA_DIR/dump.rdb" "$DATA_DIR/nodes.conf"
    }
    BeforeEach 'prepare_data'

    It 'uploads exactly one newline when Redis 5.0.12 has no ACL file'
      export SERVICE_VERSION=5.0.12
      When run bash ../dataprotection/backup.sh
      The status should be success
      The output should include 'save data file successfully'
      The contents of file "$DP_BACKUP_INFO_FILE" should include '"totalSize":"42"'
      Assert cmp -s "$tmp_dir/placeholder" "$remote_acl"
    End

    Context 'with an existing ACL file'
      Parameters
        '5.0.12'
        '7.2.4'
      End

      It "uploads the original bytes on Redis $1"
        export SERVICE_VERSION="$1"
        echo 'user example on +ping' > "$DATA_DIR/users.acl"
        When run bash ../dataprotection/backup.sh
        The status should be success
        The output should include 'save data file successfully'
        Assert cmp -s "$DATA_DIR/users.acl" "$remote_acl"
      End
    End

    Context 'without an ACL file'
      Parameters
        '6.2.17'
        '7.2.4'
        'unset'
      End

      It "fails when SERVICE_VERSION is $1"
        if [ "$1" != unset ]; then export SERVICE_VERSION="$1"; fi
        When run bash ../dataprotection/backup.sh
        The status should be failure
        The output should include 'failed with exit code'
        The path "$DP_BACKUP_INFO_FILE.exit" should be file
        The path "$remote_acl" should not be exist
      End
    End
  End

  Describe 'backup_for_rebuild.sh'
    It 'uploads nodes.conf and exactly one newline when Redis 5.0.12 has no ACL file'
      export SERVICE_VERSION=5.0.12
      touch "$DATA_DIR/nodes.conf"
      When run bash ../dataprotection/backup_for_rebuild.sh
      The status should be success
      The output should include 'save data file successfully'
      The path "$DP_BACKUP_BASE_PATH/nodes.conf" should be file
      Assert cmp -s "$tmp_dir/placeholder" "$remote_acl"
      The contents of file "$DP_BACKUP_INFO_FILE" should include '"totalSize":"42"'
      The path "$DP_BACKUP_INFO_FILE.exit" should not be exist
    End

    Context 'with an existing ACL file'
      Parameters
        '5.0.12'
        '7.2.4'
      End

      It "uploads the original bytes on Redis $1"
        export SERVICE_VERSION="$1"
        echo 'user example on +ping' > "$DATA_DIR/users.acl"
        When run bash ../dataprotection/backup_for_rebuild.sh
        The status should be success
        The output should include 'save data file successfully'
        Assert cmp -s "$DATA_DIR/users.acl" "$remote_acl"
      End
    End

    Context 'without an ACL file'
      Parameters
        '6.2.17'
        '7.2.4'
        'unset'
      End

      It "fails when SERVICE_VERSION is $1"
        if [ "$1" != unset ]; then export SERVICE_VERSION="$1"; fi
        When run bash ../dataprotection/backup_for_rebuild.sh
        The status should be failure
        The output should include 'failed with exit code'
        The path "$DP_BACKUP_INFO_FILE.exit" should be file
        The path "$remote_acl" should not be exist
      End
    End
  End

  Describe 'restore-cluster-users.sh'
    It 'restores the placeholder ACL file and marks the instance for rebuild'
      export REBUILD_CLUSTER_INSTANCE=true
      cp "$tmp_dir/placeholder" "$remote_acl"
      When run bash ../dataprotection/restore-cluster-users.sh
      The status should be success
      Assert cmp -s "$tmp_dir/placeholder" "$DATA_DIR/users.acl"
      The path "$DATA_DIR/rebuild.flag" should be file
    End

    It 'fails if the backup lacks users.acl'
      When run bash ../dataprotection/restore-cluster-users.sh
      The status should be failure
    End
  End
End
