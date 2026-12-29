# shellcheck shell=bash

Describe "NebulaGraph BR postReady"
  setup_restore() {
    tools=$(mktemp -d)
    export tools KUBE_SA_DIR="$tools" DATASAFED_CONF="$tools/conf" DP_TERMINATION_LOG="$tools/term"
    export CLUSTER_NAMESPACE=demo NEBULA_METAD_SVC=m.meta-headless.demo.svc:9559
    export GRAPHD_POD_FQDNS=g STORAGED_POD_FQDNS=s IS_STORAGED=true NEBULA_BR_GUARD_TIMEOUT=0
    export DP_DATASAFED_BIN_PATH="$tools" DP_BACKUP_BASE_PATH=backup
    echo test-token > "$tools/token"
    echo 'root = bucket' > "$DATASAFED_CONF"
    echo '{}' > "$tools/env"
    touch "$tools/ca.crt" "$tools/events" "$DP_TERMINATION_LOG"
    helm template kb-addon-nebula .. --show-only templates/actionset.yaml |
      ruby -ryaml -e 'puts YAML.load(STDIN.read).dig("spec", "restore", "postReady", 0, "job", "command").last' > "$tools/restore"
    cat > "$tools/stub" <<'STUB'
#!/bin/bash
case ${0##*/} in
  timeout) echo probe >> "$tools/events"; [ "$offline" != true ] ;;
  sleep) exit 0 ;;
  datasafed) echo /backup/1/ ;;
  br) echo br >> "$tools/events"; [ "$failure" != br ] ;;
  curl)
    url=${!#}
    if [[ $url == */deleteSignal ]]; then
      echo "${url%:8999/*}" >> "$tools/events"
      [ "$failure" != cleanup ] || exit 7
      if [ "$failure" = transient ] && [ ! -f "$tools/retried" ]; then touch "$tools/retried"; exit 7; fi
      echo "signal file deleted successfully"
      exit 0
    fi
    [[ $url == https://kubernetes.default.svc/api/v1/namespaces/demo/configmaps/meta-env ]] || exit 1
    [[ $* != *test-token* ]] || exit 1
    [[ $(<"${9#@}") == "Authorization: Bearer test-token" ]] || exit 1
    if [[ $* == *"-X PATCH"* ]]; then
      echo PATCH >> "$tools/events"
      [ "$failure" != patch ] || exit 22
      echo "${@: -2:1}" > "$tools/env"
    else
      [ "${IS_STORAGED:-}" != true ] || [[ $* == *"--retry 5 --retry-connrefused"* ]] || exit 1
      echo GET >> "$tools/events"
      [ "$failure" != get ] || exit 22
      cat "$tools/env"
    fi ;;
esac
STUB
    chmod +x "$tools/stub"
    for tool in timeout sleep datasafed br curl; do ln -s stub "$tools/$tool"; done
  }
  cleanup_restore() { rm -rf "$tools"; }
  Before "setup_restore"
  After "cleanup_restore"

  restore() { PATH="$tools:$PATH" "$SHELLSPEC_SHELL" "$tools/restore"; }
  late_graphd() {
    restore || return 1
    export IS_STORAGED=false offline=true
    restore && restore
  }

  It "reports missing restore mode in both logs when graphd alone restores"
    export IS_STORAGED=false offline=true
    msg='NebulaGraph BR restore needs ALL components in restore mode, but metad m.meta-headless.demo.svc is not. Set restore parameter dataprotection.kubeblocks.io/source-target-name=<any>.'
    When call restore
    The status should eq 1
    The output should eq "$msg"
    The contents of file "$DP_TERMINATION_LOG" should eq "$msg"
    The contents of file "$tools/events" should eq $'probe\nGET'
  End

  It "accepts reachable metad agents without calling Kubernetes"
    unset IS_STORAGED
    export NEBULA_METAD_SVC=m1,m2 DATASAFED_CONF="$tools/missing"
    When call restore
    The status should be success
    The output should include "storaged"
    The contents of file "$tools/events" should eq $'probe\nprobe'
  End

  It "accepts late graphd and its retry after cleanup without repeating BR"
    When call late_graphd
    The status should be success
    The output should include "already completed"
    The contents of file "$tools/events" should eq $'GET\nbr\nhttp://m.meta-headless.demo.svc\nhttp://g\nhttp://s\nPATCH\nprobe\nGET\nprobe\nGET'
  End

  It "skips a storaged retry after restore completion"
    echo '{"metadata":{"annotations":{"nebula.kubeblocks.io/br-restore-completed":"true"}}}' > "$tools/env"
    export DATASAFED_CONF="$tools/missing"
    When call restore
    The status should eq 0
    The output should include "already completed"
    The contents of file "$tools/events" should eq "GET"
  End

  Context "storaged failure"
    Parameters
      get 'Failed to read restore status from https://kubernetes.default.svc/api/v1/namespaces/demo/configmaps/meta-env' GET
      br '' $'GET\nbr'
      cleanup 'Timed out deleting restore signal on m.meta-headless.demo.svc' $'GET\nbr\nhttp://m.meta-headless.demo.svc'
      patch 'Failed to mark restore completed on https://kubernetes.default.svc/api/v1/namespaces/demo/configmaps/meta-env' $'GET\nbr\nhttp://m.meta-headless.demo.svc\nhttp://g\nhttp://s\nPATCH'
    End
    It "fails at the first unsuccessful restore, cleanup or PATCH step"
      export failure="$1" NEBULA_BR_SIGNAL_TIMEOUT=0
      When call restore
      The status should eq 1
      The stderr should eq "$2"
      The contents of file "$tools/events" should eq "$3"
    End
  End
  Context "storaged preflight"
    Parameters
      CLUSTER_NAMESPACE ''
      NEBULA_METAD_SVC m:9559
      NEBULA_METAD_SVC m.-headless.demo.svc:9559
    End
    It "rejects invalid ConfigMap targets before running BR"
      printf -v "$1" '%s' "$2"
      When call restore
      The status should eq 1
      The stderr should include "Cannot derive metad env ConfigMap URL"
      The contents of file "$tools/events" should eq ""
    End
  End

  It "retries a transient deleteSignal failure before marking completion"
    export failure=transient
    When call restore
    The status should be success
    The contents of file "$tools/events" should eq $'GET\nbr\nhttp://m.meta-headless.demo.svc\nhttp://m.meta-headless.demo.svc\nhttp://g\nhttp://s\nPATCH'
  End
End
