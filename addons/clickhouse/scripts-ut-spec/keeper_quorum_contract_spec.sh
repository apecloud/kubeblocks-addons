# shellcheck shell=bash
# shellcheck disable=SC2034

render_clickhouse_template() {
  helm template clickhouse .. --show-only "$1"
}

rendered_metadata_name() {
  local rendered
  rendered=$(render_clickhouse_template "$1") || return

  printf '%s\n' "$rendered" | awk '
    $0 == "metadata:" { in_metadata = 1; next }
    in_metadata && $1 == "name:" && !found { name = $2; found = 1; in_metadata = 0 }
    END { print name }
  '
}

rendered_role_quorum_value() {
  local role="$2"
  local rendered
  rendered=$(render_clickhouse_template "$1") || return

  printf '%s\n' "$rendered" | awk -v role="$role" '
    !seen_role && $0 ~ "^[[:space:]]*- name: " role "$" { in_role = 1; seen_role = 1; next }
    in_role && $0 ~ "^[[:space:]]*- name:" { in_role = 0; done = 1 }
    in_role && $1 == "participatesInQuorum:" && !done { value = $2; in_role = 0; done = 1 }
    END { print value }
  '
}

rendered_component_def_reference() {
  local rendered
  rendered=$(render_clickhouse_template "$1") || return

  printf '%s\n' "$rendered" |
    awk '$1 == "componentDef:" && !found { value = $2; found = 1 } END { print value }'
}

rendered_keeper_selector_contract() {
  local cluster_definition component_version cluster_selector version_selector
  cluster_definition=$(render_clickhouse_template templates/clusterdefinition.yaml) || return
  component_version=$(render_clickhouse_template templates/cmpv.yaml) || return

  cluster_selector=$(printf '%s\n' "$cluster_definition" |
    awk '$1 == "compDef:" && $2 ~ /^\^clickhouse-keeper-/ && !found { value = $2; found = 1 } END { print value }')
  version_selector=$(printf '%s\n' "$component_version" |
    awk '$1 == "-" && $2 ~ /^\^clickhouse-keeper-/ && !found { value = $2; found = 1 } END { print value }')
  printf '%s|%s\n' "$cluster_selector" "$version_selector"
}

rendered_keeper_bypass_count() {
  local rendered
  rendered=$(render_clickhouse_template templates/cmpd-keeper.yaml) || return
  printf '%s\n' "$rendered" | grep -cF 'apps.kubeblocks.io/skip-immutable-check:' || true
}

rendered_old_version_reference_count() {
  local rendered
  rendered=$(helm template clickhouse ..) || return
  printf '%s\n' "$rendered" | grep -cF '1.2.0-alpha.0' || true
}

Describe "ClickHouse Keeper quorum role contract"
  Context "voting membership"
    Parameters
      templates/cmpd-keeper.yaml leader true
      templates/cmpd-keeper.yaml follower true
      templates/cmpd-keeper.yaml observer false
      templates/cmpd-keeper-22.yaml leader true
      templates/cmpd-keeper-22.yaml follower true
      templates/cmpd-keeper-22.yaml observer false
    End
    It "sets quorum participation for $2 in $1 to $3"
      When call rendered_role_quorum_value "$1" "$2"
      The status should be success
      The output should eq "$3"
    End
  End

  It "publishes a new versioned Keeper ComponentDefinition"
    When call rendered_metadata_name templates/cmpd-keeper.yaml
    The status should be success
    The output should eq "clickhouse-keeper-1.2.0-alpha.1"
  End

  It "moves the ClickHouse ComponentDefinition to the same chart version"
    When call rendered_metadata_name templates/cmpd-ch.yaml
    The status should be success
    The output should eq "clickhouse-1.2.0-alpha.1"
  End

  It "moves the Keeper ParametersDefinition reference to the new name"
    When call rendered_component_def_reference templates/paramsdef-keeper.yaml
    The status should be success
    The output should eq "clickhouse-keeper-1.2.0-alpha.1"
  End

  It "moves the ClickHouse config ParametersDefinition reference to the new name"
    When call rendered_component_def_reference templates/paramsdef-config.yaml
    The status should be success
    The output should eq "clickhouse-1.2.0-alpha.1"
  End

  It "moves the ClickHouse user ParametersDefinition reference to the new name"
    When call rendered_component_def_reference templates/paramsdef-user.yaml
    The status should be success
    The output should eq "clickhouse-1.2.0-alpha.1"
  End

  It "keeps topology and ComponentVersion selectors compatible with the new Keeper name"
    When call rendered_keeper_selector_contract
    The status should be success
    The output should eq "^clickhouse-keeper-(1|22-1).*|^clickhouse-keeper-(1|22-1).*"
  End

  It "does not retain the immutable-check bypass on the new Keeper definition"
    When call rendered_keeper_bypass_count
    The status should be success
    The output should eq "0"
  End

  It "does not render references to the old chart version"
    When call rendered_old_version_reference_count
    The status should be success
    The output should eq "0"
  End

  Context "when the first componentDef reference is empty"
    Mock render_clickhouse_template
      printf 'componentDef:\ncomponentDef: later\n'
    End

    It "does not replace it with a later reference"
      When call rendered_component_def_reference ignored.yaml
      The status should be success
      The output should eq ""
    End
  End

  Context "when the first matching role omits participatesInQuorum"
    Mock render_clickhouse_template
      printf '%s\n' '- name: leader' '- name: follower' '- name: leader' '  participatesInQuorum: true'
    End

    It "does not accept the value from a duplicate later role"
      When call rendered_role_quorum_value ignored.yaml leader
      The status should be success
      The output should eq ""
    End
  End
End
