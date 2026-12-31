# shellcheck shell=bash

Describe "ProxySQL metrics"
  check_metrics() {
    local config enabled
    for enabled in false true; do
      config=$(helm template mysql .. --show-only templates/configmap-proxysql.yaml \
        --set proxysql.metrics.enabled="$enabled") || return 1
      [[ "$config" == *"{{- \$hosts"* ]] || return 1
      if [[ "$enabled" == true ]]; then
        [[ "$config" == *"restapi_enabled=true"* && "$config" == *"restapi_port=6070"* ]] || return 1
      else
        [[ "$config" != *restapi_* ]] || return 1
      fi
    done
  }

  It "enables the existing metrics port only on opt-in and preserves runtime templates"
    When call check_metrics
    The status should be success
  End
End
