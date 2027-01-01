# shellcheck shell=sh

Describe "FalkorDB lifecycle action fields"
  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available

  prepare_chart() {
    chart_root="$SHELLSPEC_TMPBASE/lifecycle-chart"
    mkdir -p "$chart_root"
    cp -R "${SHELLSPEC_PROJECT_ROOT:?}/addons/falkordb" "${SHELLSPEC_PROJECT_ROOT:?}/addons/kblib" "$chart_root/"
    helm dependency build --skip-refresh "$chart_root/falkordb" >/dev/null
  }
  BeforeAll prepare_chart

  render_action_field() {
    tmp_render=$chart_root/render.yaml
    helm template test "$chart_root/falkordb" \
      --show-only "templates/cmpd-falkordb-$1.yaml" >"$tmp_render" || return $?
    awk -v action="$2" -v field="$3" '
      $0 == "    " action ":" { found = 1; next }
      found && /^ {0,4}[^ ]/ { exit }
      found && /^      [^ ]/ { in_exec = ($1 == "exec:") }
      found && field == "timeoutSeconds" && /^      timeoutSeconds:/ { print $2 }
      in_exec && field == "targetPodSelector" && /^        targetPodSelector:/ { print $2 }
    ' "$tmp_render"
  }
  It "allows any cluster pod to execute memberLeave"
    When call render_action_field cluster memberLeave targetPodSelector
    The status should be success
    The output should eq "Any"
  End

  Parameters
    sentinel memberLeave
    cluster memberLeave
    cluster switchover
  End
  It "gives $1 $2 a 60 second timeout"
    When call render_action_field "$1" "$2" timeoutSeconds
    The status should be success
    The output should eq 60
  End
End
