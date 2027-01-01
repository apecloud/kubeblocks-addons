# shellcheck shell=bash

Describe "Redis Cluster lifecycle action contract"
  repo_root() {
    # Expand the exit code in the generated script.
    # shellcheck disable=SC2016
    printf "%s" "${SHELLSPEC_CWD:?}"
  }

  chart_path() {
    # Expand the exit code in the generated script.
    # shellcheck disable=SC2016
    printf "%s/addons/redis" "$(repo_root)"
  }

  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  ruby_not_available() { ! command -v ruby >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available
  Skip if "ruby not available" ruby_not_available

  render_lifecycle_templates() {
    tmp_render=$(mktemp)
    helm template test "$(chart_path)" \
      --dependency-update \
      --show-only templates/cmpd-redis-cluster.yaml \
      --show-only templates/shardingdefinition.yaml >"$tmp_render"
  }

  extract_lifecycle_command() {
    action=$1
    major=${2:-7}
    ruby -ryaml -e '
      documents = YAML.load_stream(File.read(ARGV.fetch(0))).compact
      action = ARGV.fetch(1)
      major = ARGV.fetch(2)
      command = if action == "postProvision"
        definition = documents.find do |document|
          document["kind"] == "ComponentDefinition" &&
            document.dig("metadata", "name").start_with?("redis-cluster-#{major}-")
        end
        abort "missing Redis Cluster #{major} ComponentDefinition" unless definition
        definition.dig("spec", "lifecycleActions", "postProvision", "exec", "command", 2)
      else
        definition = documents.find { |document| document["kind"] == "ShardingDefinition" }
        abort "missing Redis ShardingDefinition" unless definition
        definition.dig("spec", "lifecycleActions", "shardRemove", "exec", "command", 2)
      end
      abort "missing #{action} shell command" unless command
      print command
    ' "$tmp_render" "$action" "$major"
  }

  write_fake_manage_script() {
    script=$1
    # Expand the exit code in the generated script.
    # shellcheck disable=SC2016
    printf '%s\n' \
      '#!/usr/bin/env bash' \
      'printf "manage stdout\\n"' \
      'printf "manage stderr\\n" >&2' \
      'exit "${FAKE_MANAGE_RC:-0}"' >"$script"
    chmod +x "$script"
  }

  run_lifecycle_command() {
    action=$1
    major=${2:-7}
    legacy=${3:-false}
    rc=${4:-0}

    render_lifecycle_templates || return $?
    tmp_scripts=$(mktemp -d)
    write_fake_manage_script "$tmp_scripts/redis-cluster-manage.sh"
    write_fake_manage_script "$tmp_scripts/redis-cluster6-manage.sh"

    command=$(extract_lifecycle_command "$action" "$major") || return $?
    # Use relative paths so a TMPDIR below /tmp cannot be substituted twice.
    command=${command//\/scripts\//.\/}
    command=${command//\/tmp\//.\/}
    (cd "$tmp_scripts" && LEGACY_REDIS=$legacy FAKE_MANAGE_RC=$rc /bin/bash -c "$command")
  }

  cleanup_lifecycle_contract() {
    [ -n "${tmp_render:-}" ] && rm -f "$tmp_render" 2>/dev/null || true
    [ -n "${tmp_scripts:-}" ] && rm -rf "$tmp_scripts" 2>/dev/null || true
  }
  AfterEach 'cleanup_lifecycle_contract'

  It "reports postProvision failure diagnostics and preserves the manage rc"
    When call run_lifecycle_command postProvision 7 false 23
    The status should eq 23
    The stderr should include "postProvision failed (exit 23)"
    The stderr should not include "manage stdout"
    The stderr should not include "manage stderr"
    The stdout should be blank
  End

  It "keeps successful postProvision output out of stderr"
    When call run_lifecycle_command postProvision 7 false 0
    The status should be success
    The stderr should be blank
  End

  It "reports modern shardRemove failure diagnostics and preserves the manage rc"
    When call run_lifecycle_command shardRemove 7 false 24
    The status should eq 24
    The stderr should include "shardRemove failed (exit 24)"
    The stderr should not include "manage stdout"
    The stderr should not include "manage stderr"
    The stdout should be blank
  End

  It "reports legacy shardRemove failure diagnostics and preserves the manage rc"
    When call run_lifecycle_command shardRemove 6 true 25
    The status should eq 25
    The stderr should include "shardRemove failed (exit 25)"
    The stderr should not include "manage stdout"
    The stderr should not include "manage stderr"
    The stdout should be blank
  End

  It "keeps successful modern shardRemove output out of stderr"
    When call run_lifecycle_command shardRemove 7 false 0
    The status should be success
    The stderr should be blank
  End

  It "keeps successful legacy shardRemove output out of stderr"
    When call run_lifecycle_command shardRemove 6 true 0
    The status should be success
    The stderr should be blank
  End
End
