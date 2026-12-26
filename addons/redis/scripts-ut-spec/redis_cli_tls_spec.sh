# shellcheck shell=sh

Describe 'Redis CLI TLS arguments in component pods'
  resolve_args() {
    SERVICE_VERSION="$1"
    REDIS_CLI_TLS_CMD="$2"
    TLS_MOUNT_PATH="$3"
    . ../scripts/redis-cli-tls.sh
    printf '%s\n' "$REDIS_CLI_TLS_CMD"
  }

  Parameters
    '6.0.20' '--tls --insecure' '/custom/tls' '--tls --cacert /custom/tls/ca.crt'
    '6.0.20' '--tls --insecure' ''            '--tls --cacert /etc/pki/tls/ca.crt'
    '6.2.17' '--tls --insecure' '/custom/tls' '--tls --insecure'
    '7.2.7'  '--tls --insecure' '/custom/tls' '--tls --insecure'
    '6.0.20' ''                 '/custom/tls' ''
    '6.0.20' '--tls --cacert /other/ca.crt' '' '--tls --cacert /other/ca.crt'
  End

  It "selects the arguments for Redis $1 with flags '$2' and mount '$3'"
    When call resolve_args "$1" "$2" "$3"
    The output should equal "$4"
  End
End
