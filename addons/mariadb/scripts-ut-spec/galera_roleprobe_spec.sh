# shellcheck shell=sh

Describe "galera-roleprobe.sh"
  setup() {
    TEST_DIR=$(mktemp -d)
    export DATA_MOUNT="$TEST_DIR"
    mkdir -p "${DATA_MOUNT}/data"
  }
  BeforeEach "setup"

  cleanup() {
    rm -rf "${TEST_DIR}"
    unset DATA_MOUNT
  }
  AfterEach "cleanup"

  It "publishes primary only when the data-plane watcher marks the node primary"
    printf "primary" > "${DATA_MOUNT}/.galera-role"

    When run sh ../scripts/galera-roleprobe.sh
    The status should be success
    The output should eq "primary"
  End

  It "refuses a stale primary marker left by a dead writer"
    # mariadb container died; kbagent keeps probing the PV-resident marker.
    printf "primary" > "${DATA_MOUNT}/.galera-role"
    touch -t 202001010000 "${DATA_MOUNT}/.galera-role"

    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "stale"
  End

  It "refuses a marker with a future mtime (clock skew is anomalous, not fresh)"
    printf "primary" > "${DATA_MOUNT}/.galera-role"
    touch -t 209901010000 "${DATA_MOUNT}/.galera-role"

    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "stale"
  End

  It "fails closed on an empty staleness threshold"
    printf "primary" > "${DATA_MOUNT}/.galera-role"
    export GALERA_ROLE_MAX_STALE_SECONDS=""

    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "misconfigured"
  End

  Parameters
    "abc"
    "-5"
    "0"
  End
  It "fails closed on a non-positive-integer staleness threshold (value=[$1])"
    printf "primary" > "${DATA_MOUNT}/.galera-role"
    export GALERA_ROLE_MAX_STALE_SECONDS="$1"

    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "misconfigured"
  End

  It "does not publish secondary while the Galera member is still joining"
    printf "secondary" > "${DATA_MOUNT}/.galera-role"

    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "not rollout-ready"
  End

  It "does not publish a role before the watcher has observed Galera state"
    When run sh ../scripts/galera-roleprobe.sh
    The status should be failure
    The stderr should include "role not ready"
  End

  It "still reads a flat volume mounted by a legacy component"
    printf "primary" > "$DATA_MOUNT/.galera-role"
    When run env -u DATA_MOUNT DATA_DIR="$TEST_DIR" sh ../scripts/galera-roleprobe.sh
    The status should be success
    The output should equal "primary"
  End
End
