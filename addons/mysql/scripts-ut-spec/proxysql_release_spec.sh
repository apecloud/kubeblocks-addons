# shellcheck shell=bash

Describe "ProxySQL optional release"
  check_release() {
    local file=templates/cpmv-proxysql.yaml image=example.invalid/proxy:3.0.11 result
    result=$(helm template mysql .. -s "$file") || return 1
    [[ "$result" == *"serviceVersion: 2.4.4"* && "$result" != *3.0.11* ]] || return 1
    result=$(helm template mysql .. -s "$file" --set cmpdNamePrefix=demo \
      --set-string image.proxySQL3011="$image") || return 1
    [[ "$result" == *"proxysql-demo"* && "$result" == *"$image"* ]] || return 1
    [[ "$result" == *"serviceVersion: 2.4.4"* && "$result" == *'serviceVersion: "3.0.11"'* ]] || return 1
    if helm template mysql .. -s "$file" --set-string image.proxySQL3011=example.invalid/proxy:latest >/dev/null 2>&1; then
      return 1
    fi
    return 0
  }

  It "retains the legacy release and requires a versioned or pinned image for 3.0.11"
    When call check_release
    The status should be success
  End
End
