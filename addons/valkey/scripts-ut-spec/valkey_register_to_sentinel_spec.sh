# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey registration with Sentinel"
  Include ./utils.sh

  It "configures four parallel syncs when registering the primary"
    cli_log="$SHELLSPEC_TMPBASE/registration.log"
    common="$SHELLSPEC_TMPBASE/registration-common.sh"
    generate_common_library "$common"
    CURRENT_POD_NAME=valkey-0
    VALKEY_COMPONENT_NAME=mycluster-valkey
    VALKEY_POD_FQDN_LIST=valkey-0.h.ns.svc
    SENTINEL_COMPONENT_NAME=mycluster-sentinel
    SENTINEL_POD_FQDN_LIST=sentinel-0.h.ns.svc
    SERVICE_PORT=6379
    unset VALKEY_ADVERTISED_PORT VALKEY_DEFAULT_PASSWORD SENTINEL_PASSWORD

    # shellcheck disable=SC2329
    valkey-cli() {
      echo "$*" >> "$cli_log"
      case "$*" in
        *" PING") echo PONG ;;
        *" SENTINEL get-master-addr-by-name "*) echo "(nil)" ;;
        *" SENTINEL monitor "*|*" SENTINEL set "*) echo OK ;;
        *) return 1 ;;
      esac
    }

    # Run the entry point in a subshell with the generated kblib.
    run_registration() (
      # shellcheck disable=SC2329
      source() {
        if [[ "$1" == /scripts/common.sh ]]; then
          builtin source "$common"
        else
          builtin source "$@"
        fi
      }
      builtin source ../scripts/valkey-register-to-sentinel.sh
    )

    When call run_registration
    The status should be success
    The stdout should include "All Sentinel pods registered successfully"
    The contents of file "$cli_log" should include "SENTINEL monitor mycluster-valkey valkey-0.h.ns.svc 6379 1"
    The contents of file "$cli_log" should include "SENTINEL set mycluster-valkey down-after-milliseconds 10000"
    The contents of file "$cli_log" should include "SENTINEL set mycluster-valkey failover-timeout 60000"
    The contents of file "$cli_log" should include "SENTINEL set mycluster-valkey parallel-syncs 4"
  End
End
