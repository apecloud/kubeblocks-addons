# shellcheck shell=bash

Describe "Valkey Sentinel parallel-syncs contract"
  register_script="../scripts/valkey-register-to-sentinel.sh"
  post_restore_script="../dataprotection/post-restore-sentinel.sh"
  member_join_script="../scripts/valkey-sentinel-member-join.sh"

  check_parallel_syncs() {
    grep -nE '^[[:space:]]*[^#]*SENTINEL set[[:space:]]+[^[:space:]]+[[:space:]]+parallel-syncs 4([[:space:]]|$)' \
      "${register_script}" "${post_restore_script}" &&
      grep -HnF '"20000" "60000" "4"' "${member_join_script}"
  }

  It "sets parallel-syncs to 4 on registration, restore and Sentinel member join"
    When call check_parallel_syncs
    The status should be success
    The stdout should include "${register_script}"
    The stdout should include "${post_restore_script}"
    The stdout should include "${member_join_script}"
  End

  It "does not set parallel-syncs to 1 on registration or restore"
    When call grep -nE 'parallel-syncs[[:space:]]+(1|"1")([[:space:]]|$)' \
      "${register_script}" "${post_restore_script}"
    The status should eq 1
    The stdout should eq ""
  End

  It "does not pass parallel-syncs 1 on Sentinel member join"
    When call grep -nF '"60000" "1"' "${member_join_script}"
    The status should eq 1
    The stdout should eq ""
  End

  check_timeouts() {
    grep -qE 'down-after-milliseconds 10000([[:space:]]|$)' "${register_script}" &&
      grep -qE 'down-after-milliseconds 20000([[:space:]]|$)' "${post_restore_script}" &&
      grep -qE 'failover-timeout 60000([[:space:]]|$)' "${register_script}" &&
      grep -qE 'failover-timeout 60000([[:space:]]|$)' "${post_restore_script}" &&
      grep -qF '"20000" "60000"' "${member_join_script}"
  }

  It "preserves the down-after and failover timeouts for each registration path"
    When call check_timeouts
    The status should be success
  End
End
