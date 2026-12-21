# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_sentinel_ping_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# shellcheck source=/dev/null
source ./utils.sh
common_library_file=$(mktemp)
generate_common_library "$common_library_file"

Describe "Redis Sentinel readiness probe"
  Include ../scripts/redis-sentinel-ping.sh
  Include "$common_library_file"

  setup() {
    ut_mode="true"
    unset REDISCLI_AUTH SENTINEL_PASSWORD SENTINEL_SERVICE_PORT REDIS_CLI_TLS_CMD
    expected_args=(--no-auth-warning -h localhost -p 26379 ping)
    cli_reply=PONG
    cli_status=0
    # Command substitution runs the mocks in a subshell.
    calls=$(mktemp)
  }
  BeforeEach 'setup'

  cleanup() { rm -f "$calls"; }
  AfterEach 'cleanup'
  cleanup_library() { rm -f "$common_library_file"; }
  AfterAll 'cleanup_library'

  timeout() {
    [[ $1 == -k && $2 == 1 && $3 == 2 ]] || return 2
    shift 3
    printf 'timeout ' >> "$calls"
    "$@"
  }

  redis-cli() {
    printf 'redis-cli' >> "$calls"
    local arg
    for arg in "${expected_args[@]}"; do
      [[ $1 == "$arg" ]] || return 2
      shift
    done
    [[ $# -eq 0 ]] || return 2
    if [[ -n ${SENTINEL_PASSWORD:-} ]]; then
      [[ ${REDISCLI_AUTH:-} == "$SENTINEL_PASSWORD" ]] || return 2
    else
      [[ -z ${REDISCLI_AUTH+x} ]] || return 2
    fi
    echo "$cli_reply"
    return "$cli_status"
  }

  sleep() { printf 'sleep' >> "$calls"; }

  It "pings port 26379 without setting credentials when no password is configured"
    When call check_redis_sentinel_ok
    The status should be success
    The output should be blank
    The stderr should be blank
    The contents of file "$calls" should equal "timeout redis-cli"
  End

  It "passes TLS arguments and a custom port with an empty password"
    SENTINEL_PASSWORD=""
    SENTINEL_SERVICE_PORT=36379
    REDIS_CLI_TLS_CMD="--tls --cacert /certs/ca.crt"
    expected_args=(--no-auth-warning --tls --cacert /certs/ca.crt -h localhost -p 36379 ping)
    When call check_redis_sentinel_ok
    The status should be success
    The output should be blank
    The stderr should be blank
    The contents of file "$calls" should equal "timeout redis-cli"
  End

  It "passes the password only through the command environment"
    SENTINEL_PASSWORD="test password *"
    When call check_redis_sentinel_ok
    The status should be success
    The output should be blank
    The stderr should be blank
    The variable REDISCLI_AUTH should be undefined
    The contents of file "$calls" should equal "timeout redis-cli"
  End

  It "reports a non-PONG reply without exposing the password or retrying"
    SENTINEL_PASSWORD="test password *"
    cli_reply="LOADING"
    When call check_redis_sentinel_ok
    The status should eq 1
    The output should be blank
    The stderr should equal "redis sentinel ping failed, response: LOADING"
    The variable REDISCLI_AUTH should be undefined
    The contents of file "$calls" should equal "timeout redis-cli"
  End

  Parameters:value 124 137
  It "reports timeout status $1 without retrying or sleeping"
    cli_status=$1
    When call check_redis_sentinel_ok
    The status should eq 1
    The output should be blank
    The stderr should equal "redis sentinel ping timed out"
    The contents of file "$calls" should equal "timeout redis-cli"
  End
End
