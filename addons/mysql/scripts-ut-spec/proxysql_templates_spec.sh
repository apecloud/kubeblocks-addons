# shellcheck shell=bash

Describe "ProxySQL template lifecycle"
  check_templates() {
    local rendered prefix suffix kind mode
    for prefix in mysql testprefix; do
      for mode in false true; do
        rendered=$(helm template mysql .. --set cmpdNamePrefix="$prefix" \
          --set proxysql.versionedTemplates="$mode" -s templates/cmpd-proxysql.yaml \
          -s templates/configmap-proxysql.yaml -s templates/scripts.yaml) || return 1
        suffix=""
        if [[ "$mode" == true ]]; then
          suffix="-$(awk '/^kind: ComponentDefinition$/ {found=1} found && /^  name:/ {print $2; exit}' <<< "$rendered")"
          [[ "$suffix" == "-proxysql-$prefix-"* ]] || return 1
        fi
        for kind in config scripts; do
          grep -Fxq "  name: proxysql-$kind$suffix" <<< "$rendered" || return 1
          grep -Fxq "      template: proxysql-$kind$suffix" <<< "$rendered" || return 1
        done
        [[ $(grep -c 'helm.sh/resource-policy: keep' <<< "$rendered") == 3 ]] || return 1
      done
    done
  }

  It "pairs config and scripts with the definition without renaming legacy defaults"
    When call check_templates
    The status should be success
  End
End
