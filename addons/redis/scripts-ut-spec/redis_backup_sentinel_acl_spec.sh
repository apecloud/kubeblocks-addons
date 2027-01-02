# shellcheck shell=bash

Describe 'Redis backup of Sentinel ACL users'
  setup() {
    tmp_dir=$(mktemp -d)
    export DATA_DIR="$tmp_dir/data" DP_BACKUP_BASE_PATH="$tmp_dir/remote"
    export DP_BACKUP_INFO_FILE="$tmp_dir/info" DP_BACKUP_NAME=backup
    export DP_DATASAFED_BIN_PATH="$tmp_dir/bin" MODE=''
    export DP_DB_HOST=localhost DP_DB_PORT=6379 DP_DB_PASSWORD='' REDIS_CLI_TLS_CMD=''
    export SENTINEL_POD_FQDN_LIST='sentinel-0,sentinel-1' SENTINEL_SERVICE_PORT=26379 SENTINEL_PASSWORD=''
    export PATH="$DP_DATASAFED_BIN_PATH:$PATH"
    mkdir -p "$DATA_DIR" "$DP_BACKUP_BASE_PATH" "$DP_DATASAFED_BIN_PATH"
    touch "$DATA_DIR/dump.rdb"
    remote_acl="$DP_BACKUP_BASE_PATH/sentinel.acl"

    cat > "$DP_DATASAFED_BIN_PATH/datasafed" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  push)
    shift
    if [ "$1" = "-z" ]; then shift 2; fi
    if [ "$1" = "-" ]; then
      cat > "$DATASAFED_BACKEND_BASE_PATH/$2"
    else
      cp "$1" "$DATASAFED_BACKEND_BASE_PATH/$2"
    fi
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
  *"-h $UNREACHABLE_SENTINEL "*'ACL LIST') exit 1 ;;
  *'-h sentinel-0 '*'ACL LIST') echo 'user from-sentinel-0 on +ping' ;;
  *'-h sentinel-1 '*'ACL LIST') echo 'user from-sentinel-1 on +ping' ;;
  *) exit 1 ;;
esac
EOF
    chmod +x "$DP_DATASAFED_BIN_PATH/datasafed" "$DP_DATASAFED_BIN_PATH/redis-cli"
  }

  cleanup() {
    rm -rf "$tmp_dir" /tmp/sentinel.acl
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  It 'saves the users of the first Sentinel'
    export UNREACHABLE_SENTINEL=none
    When run bash ../dataprotection/backup.sh
    The status should be success
    The output should include 'save data file successfully'
    The stderr should include 'dump.rdb'
    The contents of file "$remote_acl" should eq 'user from-sentinel-0 on +ping'
  End

  It 'falls back to the next Sentinel when the first one is unreachable'
    export UNREACHABLE_SENTINEL=sentinel-0
    When run bash ../dataprotection/backup.sh
    The status should be success
    The output should include 'save data file successfully'
    The stderr should include 'dump.rdb'
    The contents of file "$remote_acl" should eq 'user from-sentinel-1 on +ping'
  End
End
