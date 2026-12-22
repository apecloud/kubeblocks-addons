# shellcheck shell=bash
Describe "Rendered synchronous reconfigure actions"
  check_actions() {
    cd "$SHELLSPEC_CWD" || return 1
    ruby hack/test-reconfigure-exec.rb
  }

  It "preserves arguments and propagates engine rejections"
    When run check_actions
    The status should be success
    The stdout should include "distinct commands passed"
  End
End
