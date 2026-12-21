# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Sentinel parallel-syncs contract"
  register_script="../scripts/valkey-register-to-sentinel.sh"
  sentinel_start_script="../scripts/valkey-sentinel-start.sh"
  post_restore_script="../dataprotection/post-restore-sentinel.sh"

  Context "Sentinel registration settings"
    set_command='^[[:space:]]*([^#]*SENTINEL set|_sentinel_set_or_warn)[[:space:]]+[^[:space:]]+[[:space:]]+'
    Parameters:value "parallel-syncs 4" "down-after-milliseconds 20000" "failover-timeout 60000"
    It "sets $1 in every registration path"
      When call grep -lE "${set_command}${1}([[:space:]]|$)" \
        "${register_script}" "${sentinel_start_script}" "${post_restore_script}"
      The status should be success
      The stdout should include "${register_script}"
      The stdout should include "${sentinel_start_script}"
      The stdout should include "${post_restore_script}"
    End
  End

  It "never limits Sentinel to one parallel sync"
    When call grep -nE 'parallel-syncs[[:space:]]+(1|"1")([[:space:]]|$)' \
      "${register_script}" "${sentinel_start_script}" "${post_restore_script}"
    The status should eq 1
    The stdout should eq ""
  End
End
