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

  render_action() {
    tmp_render=$(mktemp -t falkordb-action-XXXXXX)
    helm template test "$(chart_path)" --show-only templates/shardingdefinition.yaml >"$tmp_render" || return $?
    awk -v name="$1:" '
      /^    [a-zA-Z]+:/ { action = ($1 == name) }
      action { print }
    ' "$tmp_render"
  }

  It "allows in-place sharding upgrades without a custom image"
    When call render_sharding_definition
    The status should be success
    The output should include 'apps.kubeblocks.io/skip-immutable-check: "true"'
    The output should not include "image:"
  End

  Context "action settings"
    Parameters
      "shardAdd" "--shard-add" "shard-add"
      "shardRemove" "--pre-terminate" "pre-terminate"
    End
    It "runs $1 asynchronously in the FalkorDB container"
      When call render_action "$1"
      The status should be success
      The output should include "container: falkordb-cluster"
      The output should include "nonBlocking: true"
      The output should include "timeoutSeconds: 3600"
      The output should include "maxRetries: 10"
      The output should include "retryIntervalSeconds: 10"
      The output should include "/scripts/falkordb-cluster-manage.sh $2 >> /tmp/$3.log 2>&1"
    End
  End

  It "waits for postProvision before shardAdd and guards against old scripts"
    When call render_action shardAdd
    The status should be success
    The output should include "preCondition: ComponentReady"
    The output should include "[ -f /scripts/falkordb-cluster-manage.sh ] || exit 1"
    The output should include "grep -q -- '--shard-add)'"
  End

  It "keeps shardRemove independent of the terminating component readiness"
    When call render_action shardRemove
    The status should be success
    The output should not include "preCondition:"
  End

  Describe "mixed-version shardAdd"
    setup_guard() { guard_dir=$(mktemp -d); }
    cleanup_guard() { rm -rf "$guard_dir"; }
    BeforeEach "setup_guard"
    AfterEach "cleanup_guard"

    run_guard() {
      render_action shardAdd > "$guard_dir/action" || return 1
      sed -n '/^          - |$/,/^      retryPolicy:/p' "$guard_dir/action" |
        sed -e '1d' -e '$d' -e "s|/scripts/|$guard_dir/|g" -e "s|/tmp/shard-add.log|$guard_dir/shard-add.log|g" > "$guard_dir/guard"
      case "$1" in
        invalid) : > "$guard_dir/falkordb-cluster-manage.sh" ;;
        legacy) echo '# --post-provision)' > "$guard_dir/falkordb-cluster-manage.sh" ;;
        current)
          printf '%s\n' '#!/bin/bash' '# --shard-add)' 'exit 7' > "$guard_dir/falkordb-cluster-manage.sh"
          chmod +x "$guard_dir/falkordb-cluster-manage.sh"
          ;;
      esac
      bash "$guard_dir/guard"
    }

    It "fails on a missing script"
      When call run_guard missing
      The status should eq 1
    End

    It "fails on an empty or unrecognized script"
      When call run_guard invalid
      The status should eq 1
    End

    It "skips only the legacy script and logs the decision"
      When call run_guard legacy
      The status should be success
      The contents of file "$guard_dir/shard-add.log" should include "legacy"
    End

    It "propagates the current script's exit status"
      When call run_guard current
      The status should eq 7
    End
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
