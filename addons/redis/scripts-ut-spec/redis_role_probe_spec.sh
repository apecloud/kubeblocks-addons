# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_role_probe_spec.sh requires Bash 4 or higher."
  exit 0
fi

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis role probe"
  Include ../scripts/redis-role-probe.sh
  Include "$common_library_file"

  # The mounted common.sh also loads the Redis 6.0 TLS compatibility script.
  load_common_library() {
    source ../scripts/redis-cli-tls.sh
  }

  setup_dbctl() {
    ut_mode=true
    calls=$(mktemp)
    export calls
    dbctl_bin=$(mktemp)
    cat > "$dbctl_bin" <<'EOF'
#!/bin/sh
[ "$#" -eq 2 ] || exit 1
printf 'dbctl %s\n' "$*" >> "$calls"
printf '%s' primary
EOF
    chmod +x "$dbctl_bin"
  }
  BeforeAll 'setup_dbctl'

  cleanup() {
    rm -f "$dbctl_bin" "$calls" "$common_library_file"
  }
  AfterAll 'cleanup'

  setup_probe() {
    : > "$calls"
    SERVICE_VERSION=5.0.12
    SERVICE_PORT=6379
    KB_CLUSTER_COMP_NAME=redis
    KB_POD_FQDN=redis-1.redis-headless.ct-test.svc.cluster.local
    CURRENT_POD_IP=172.22.19.31
    SENTINEL_COMPONENT_NAME=redis-sentinel
    SENTINEL_PASSWORD=sentinel-pass
    REDIS_DEFAULT_PASSWORD=redis-pass
    unset SENTINEL_HEADLESS_SERVICE_NAME SENTINEL_SERVICE_PORT CUSTOM_SENTINEL_MASTER_NAME
    unset FIXED_POD_IP_ENABLED LOAD_BALANCER_ENABLED REDIS_ADVERTISED_PORT
    unset REDIS_LB_ADVERTISED_PORT REDIS_LB_ADVERTISED_HOST REDIS_HOST_NETWORK_PORT REDIS_CLI_TLS_CMD
    sentinel_reply='172.22.19.31\n6379'
    sentinel_rc=0
    local_reply='# Replication\r\nrole:master\r\nconnected_slaves:1\r\n'
    local_rc=0
  }
  BeforeEach 'setup_probe'

  timeout() {
    printf 'timeout %s ' "$1" >> "$calls"
    shift
    "$@"
  }

  redis-cli() {
    printf 'redis-cli %s\n' "$*" >> "$calls"
    case "$*" in
      *' SENTINEL get-master-addr-by-name '*)
        printf '%b' "$sentinel_reply"
        return "$sentinel_rc" ;;
      *' INFO replication')
        printf '%b' "$local_reply"
        return "$local_rc" ;;
      *) return 1 ;;
    esac
  }

  Context "existing dbctl paths"
    Parameters
      SERVICE_VERSION 6.2.17
      SERVICE_VERSION 7.2.4
      SENTINEL_COMPONENT_NAME ''
      FIXED_POD_IP_ENABLED true
      FIXED_POD_IP_ENABLED false
      LOAD_BALANCER_ENABLED true
      REDIS_ADVERTISED_PORT 31000
      REDIS_LB_ADVERTISED_PORT 6379
      REDIS_LB_ADVERTISED_HOST 10.0.0.8
      REDIS_HOST_NETWORK_PORT 31001
    End
    It "runs only dbctl redis getrole for $1=$2"
      printf -v "$1" '%s' "$2"
      When run main
      The status should be success
      The entire stdout should eq "primary"
      The contents of file "$calls" should eq "dbctl redis getrole"
    End
  End

  Context "default dynamic Pod IP"
    Parameters
      5.0.12
      6.0.20
      6.1.0
    End
    It "recognizes the current Pod IP on Redis $1 without querying local Redis"
      SERVICE_VERSION=$1
      When run main
      The status should be success
      The entire stdout should eq "primary"
      The contents of file "$calls" should eq "timeout 2 redis-cli -h redis-sentinel-headless -p 26379 -a sentinel-pass SENTINEL get-master-addr-by-name redis"
    End
  End

  Context "a valid Sentinel answer takes precedence over local INFO"
    Parameters
      secondary 172.22.19.32 6379
      secondary 172.22.19.31 6380
      primary redis-1.redis-headless.ct-test.svc.cluster.local. 6379
      secondary redis-10.redis-headless.ct-test.svc.cluster.local 6379
    End
    It "reports $1 for $2 port $3"
      sentinel_reply="$2\n$3"
      When run main
      The status should be success
      The entire stdout should eq "$1"
      The contents of file "$calls" should not include "INFO replication"
    End
  End

  It "does not match a Pod IP that is only a prefix of the primary IP"
    CURRENT_POD_IP=172.22.19.3
    When run main
    The status should be success
    The entire stdout should eq "secondary"
  End

  It "does not match every host when the Pod FQDN is empty"
    KB_POD_FQDN=''
    sentinel_reply='172.22.19.32\n6379'
    When run main
    The status should be success
    The entire stdout should eq "secondary"
  End

  It "matches an IPv6 Pod IP exactly"
    CURRENT_POD_IP=fd00::5
    sentinel_reply='fd00::5\n6379'
    When run main
    The status should be success
    The entire stdout should eq "primary"
    The contents of file "$calls" should not include "INFO replication"
  End

  It "uses the configured Sentinel endpoint and master name"
    SENTINEL_HEADLESS_SERVICE_NAME=custom-headless
    SENTINEL_SERVICE_PORT=26380
    CUSTOM_SENTINEL_MASTER_NAME=custom-master
    When run main
    The status should be success
    The entire stdout should eq "primary"
    The contents of file "$calls" should eq "timeout 2 redis-cli -h custom-headless -p 26380 -a sentinel-pass SENTINEL get-master-addr-by-name custom-master"
  End

  Context "Sentinel is unavailable or has no usable answer"
    Parameters
      empty 0 ''
      noauth 0 'NOAUTH Authentication required.'
      malformed 0 '172.22.19.32\ninvalid'
      failure 1 '172.22.19.32\n6379'
      timeout 124 '172.22.19.32\n6379'
    End
    It "falls back to local INFO for $1"
      sentinel_rc=$2
      sentinel_reply=$3
      When run main
      The status should be success
      The entire stdout should eq "primary"
      The contents of file "$calls" should eq "timeout 2 redis-cli -h redis-sentinel-headless -p 26379 -a sentinel-pass SENTINEL get-master-addr-by-name redis
timeout 1 redis-cli -h 127.0.0.1 -p 6379 -a redis-pass INFO replication"
    End
  End

  It "does not treat two empty addresses as a primary match"
    CURRENT_POD_IP=''
    sentinel_reply='\n6379'
    local_reply='role:slave'
    When run main
    The status should be success
    The entire stdout should eq "secondary"
    The contents of file "$calls" should include "INFO replication"
  End

  It "keeps tracing off during a production fallback when invoked without -x"
    ut_mode=false
    sentinel_reply=''
    When run main
    The status should be success
    The entire stdout should eq "primary"
    The entire stderr should eq ""
  End

  traced_probe() {
    set -x
    main
  }

  It "hides both passwords during a traced fallback"
    ut_mode=false
    sentinel_reply=''
    When run traced_probe
    The status should be success
    The entire stdout should eq "primary"
    The stderr should not include "$SENTINEL_PASSWORD"
    The stderr should not include "$REDIS_DEFAULT_PASSWORD"
  End

  It "forwards Redis 6.0 TLS options and omits absent passwords on both queries"
    SERVICE_VERSION=6.0.20
    REDIS_CLI_TLS_CMD="--tls --insecure"
    TLS_MOUNT_PATH=/tls
    unset SENTINEL_PASSWORD REDIS_DEFAULT_PASSWORD SERVICE_PORT
    sentinel_reply=''
    local_reply='# Replication\nrole:slave\nmaster_link_status:up'
    When run main
    The status should be success
    The entire stdout should eq "secondary"
    The contents of file "$calls" should eq "timeout 2 redis-cli --tls --cacert /tls/ca.crt -h redis-sentinel-headless -p 26379 SENTINEL get-master-addr-by-name redis
timeout 1 redis-cli --tls --cacert /tls/ca.crt -h 127.0.0.1 -p 6379 INFO replication"
  End

  Context "local Redis cannot confirm a role"
    Parameters
      failure 1 'role:master'
      timeout 124 'role:slave'
      noauth 0 'NOAUTH Authentication required.'
      noperm 0 'NOPERM no permission'
      error 0 'ERR unknown command'
      empty 0 ''
      partial 0 'role:mastering'
      embedded 0 'other_role:slave'
    End
    It "fails without emitting a role for $1"
      sentinel_reply=''
      local_rc=$2
      local_reply=$3
      When run main
      The status should eq 1
      The entire stdout should eq ""
      The contents of file "$calls" should include "INFO replication"
    End
  End
End
