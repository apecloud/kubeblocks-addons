# shellcheck shell=sh

Describe "FalkorDB sharding lifecycle image contract"
  repo_root() {
    printf "%s" "${SHELLSPEC_CWD:?}"
  }

  chart_path() {
    printf "%s/addons/falkordb" "$(repo_root)"
  }

  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available

  render_sharding_definition() {
    tmp_render=$(mktemp -t falkordb-sharding-render-XXXXXX)
    helm template test "$(chart_path)" >"$tmp_render" || return $?
    awk '
      capture && /^---$/ { exit }
      $0 == "kind: ShardingDefinition" { capture = 1 }
      capture { print }
    ' "$tmp_render"
  }

  render_cluster_component_version() {
    tmp_render=$(mktemp -t falkordb-cluster-version-render-XXXXXX)
    helm template test "$(chart_path)" \
      --show-only templates/cmpv-falkordb-cluster.yaml >"$tmp_render" || return $?
    cat "$tmp_render"
  }

  render_action_field() {
    tmp_render=$(mktemp -t falkordb-action-render-XXXXXX)
    helm template test "$(chart_path)" \
      --show-only "templates/cmpd-falkordb-$1.yaml" >"$tmp_render" || return $?
    awk -v action="$2" -v field="$3" '
      $0 == "    " action ":" { found = 1; next }
      found && /^ {0,4}[^ ]/ { exit }
      found && /^      [^ ]/ { in_exec = ($1 == "exec:") }
      found && field == "timeoutSeconds" && /^      timeoutSeconds:/ { print $2 }
      in_exec && field == "targetPodSelector" && /^        targetPodSelector:/ { print $2 }
    ' "$tmp_render"
  }

  cleanup_render() {
    [ -n "${tmp_render:-}" ] && rm -f "$tmp_render" 2>/dev/null || true
  }
  AfterEach 'cleanup_render'

  It "shares FalkorDB container resources without a custom exec image"
    When call render_sharding_definition
    The status should be success
    The output should include "container: falkordb-cluster"
    The output should not include "image:"
  End

  It "allows the same-name ShardingDefinition lifecycle spec to upgrade"
    When call render_sharding_definition
    The status should be success
    The output should include 'apps.kubeblocks.io/skip-immutable-check: "true"'
  End

  It "keeps lifecycle action images versioned by ComponentVersion"
    When call render_cluster_component_version
    The status should be success
    The output should include "serviceVersion: 4.12.5"
    The output should include "postProvision: docker.io/falkordb/falkordb:v4.12.5"
    The output should include "serviceVersion: 4.14.12"
    The output should include "postProvision: docker.io/falkordb/falkordb:v4.14.12"
  End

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
