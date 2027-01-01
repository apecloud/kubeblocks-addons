# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey Cluster chart contract"
  chart=../../../addons-cluster/valkey
  build_dependencies() {
    helm dependency build --skip-refresh .. >/dev/null && helm dependency build --skip-refresh "$chart" >/dev/null
  }
  BeforeAll 'build_dependencies'
  render_cluster() {
    helm template demo "$chart" --set mode=cluster "$@"
  }
  render_addon() {
    helm template demo .. --show-only "templates/$1.yaml"
  }

  Context "input cases"
    Parameters
      'cluster.shards=2'
      'cluster.shards=33'
      'cluster.shards=3.5'
      'cluster.replicas=0'
      'cluster.replicas=6'
      'cluster.replicas=null'
      'version=8.1.3'
      'version=10.0.0'
      'version=9x'
      'tlsEnable=true'
      'nodePortEnabled=true'
      'loadBalancerEnabled=true'
      'customSecretName=test'
      'customSecretNamespace=demo'
      'prometheus.enabled=true'
      'extra.disableExporter=false'
    End
    It "rejects $1 in cluster mode"
      When call render_cluster --set "$1"
      The status should be failure
      The stderr should not eq ""
    End
  End

  Context "input cases"
    Parameters
      3 1
      32 5
    End
    It "renders $1 shards with $2 pods each and matching affinity labels"
      When call render_cluster --set "cluster.shards=$1,cluster.replicas=$2,podAntiAffinityEnabled=true"
      The status should be success
      The stdout should include "topology: cluster"
      The stdout should include "shards: $1"
      The stdout should include "replicas: $2"
      The stdout should include "podAntiAffinity:"
      The stdout should include 'apps.kubeblocks.io/sharding-name: "shard"'
      The stdout should not include "valkey-cluster-shard"
      The stdout should not include "componentSpecs:"
      The stdout should not include "sentinel"
    End
  End

  It "defaults to three shards of two pods"
    When call render_cluster
    The status should be success
    The stdout should include "shards: 3"
    The stdout should include "replicas: 2"
  End

  It "keeps only the ten existing resources and three topologies on an 8-only upgrade"
    render_eight_only() {
      local values manifest
      values=$(jq '{valkeyVersions: [.valkeyVersions[] | select(.major=="8")]}' ../values.yaml) || return 1
      manifest=$(helm template demo .. -f - <<< "$values") || return 1
      awk '
        /^kind:/ {kind=$2}
        /^  name:/ {
          sub(/^valkey-scripts-template-[0-9.]+$/, "valkey-scripts-template", $2)
          name=$2
          if (kind=="ComponentVersion") versions[name]=1
          print kind, name
        }
        kind=="ComponentVersion" && /^    - compDefs:/ {rules[name]=1}
        kind=="ComponentVersion" && /^    - name:/ {releases[name]=1}
        kind=="ClusterDefinition" && /^    - name:/ {print "Topology", $3}
        END {for (v in versions) if (!rules[v] || !releases[v]) print "empty ComponentVersion", v}
      ' <<< "$manifest" | LC_ALL=C sort
    }
    When call render_eight_only
    The status should be success
    The stdout should eq "ActionSet valkey-physical-br
BackupPolicyTemplate valkey-backup-policy-template
ClusterDefinition valkey
ComponentDefinition valkey-8
ComponentDefinition valkey-sentinel-8
ComponentVersion valkey
ComponentVersion valkey-sentinel
ConfigMap valkey-config-template
ConfigMap valkey-scripts-template
ParametersDefinition valkey8-pd
Topology replication
Topology replication-8
Topology standalone"
  End

  It "mirrors all major 9 releases and the configured component service version"
    check_versions() {
      local manifest expected actual version
      manifest=$(render_addon cmpd-valkey-cluster) || return 1
      expected=$(jq -r '.valkeyVersions[] | select(.major=="9") | .mirrorVersions[].version' ../values.yaml) || return 1
      actual=$(awk '/^  releases:/ {releases=1} releases && /^    - name:/ {print $3}' <<< "$manifest")
      [ -n "$expected" ] && [ "$actual" = "$expected" ] || return 1
      for version in 9.0.0 9.0.4 9.1.0; do
        grep -Fxq "$version" <<< "$actual" || return 1
      done
      version=$(jq -r '.valkeyVersions[] | select(.major=="9") | .serviceVersion' ../values.yaml) || return 1
      [ "$(awk '/^  serviceVersion:/ {print $2}' <<< "$manifest")" = "$version" ] || return 1
      for version in $expected 9.8 9.99.42; do
        render_cluster --set-string "version=$version" | grep -Fq "serviceVersion: \"$version\"" || return 1
      done
    }
    When call check_versions
    The status should be success
  End

  It "uses an independent versioned script bundle with every mounted command"
    When call render_addon cluster-scripts-template
    The status should be success
    The stdout should include "name: valkey-cluster-scripts-template-"
    The stdout should not include "  common.sh: |-"
    The stdout should include "  check-role.sh: |-"
    The stdout should include "  manage.sh: |-"
    The stdout should include "  member.sh: |-"
    The stdout should include "  ready.sh: |-"
    The stdout should include "  roster.sh: |-"
    The stdout should include "  server-start.sh: |-"
    The stdout should include "  switchover.sh: |-"
    The stdout should not include "valkey-start.sh:"
    The stdout should not include "/scripts/valkey-cluster-"
  End

  It "passes a custom PVC mount to the cluster startup script"
    When call helm template demo .. --show-only templates/cmpd-valkey-cluster.yaml --set dataMountPath=/mnt/valkey
    The status should be success
    The stdout should include 'mountPath: /mnt/valkey'
    The stdout should include 'name: VALKEY_DATA_DIR
      value: "/mnt/valkey"'
  End

  It "ships the migration guard and no static PVC paths"
    When call render_addon cluster-scripts-template
    The status should be success
    The stdout should include "cluster-allow-replica-migration no"
    The stdout should not include "cluster-databases"
    The stdout should not include "/data/nodes.conf"
    The stdout should not include "/data/running.log"
    The stdout should not include "dir /data"
  End

  It "does not leak cluster scripts into the legacy bundle"
    When call render_addon scripts-template
    The status should be success
    The stdout should not include "  manage.sh:"
    The stdout should not include "  roster.sh:"
  End

  It "provisions shards in parallel and removes them serially with a shared account"
    When call render_addon shardingdefinition
    The status should be success
    The stdout should include "minShards: 3"
    The stdout should include "maxShards: 32"
    The stdout should include "provisionStrategy: Parallel"
    The stdout should include "updateStrategy: Serial"
    The stdout should include "shared: true"
    The stdout should include "/scripts/manage.sh --shard-remove"
    The stdout should include "fieldPath: metadata.name"
    The stdout should include 'name: VALKEY_CLUSTER_SOFT_DEADLINE
            value: "120"'
    The stdout should include "nonBlocking: true"
    The stdout should include "timeoutSeconds: 600"
    The stdout should include "maxRetries: 20"
    The stdout should include "retryIntervalSeconds: 5"
    The stdout should not include "retryInterval:"
  End

  It "limits the component to Valkey 9 and the supported lifecycle"
    When call render_addon cmpd-valkey-cluster
    The status should be success
    The stdout should include "name: valkey-cluster-9"
    The stdout should not include "retryInterval:"
    The stdout should not include "name: valkey-cluster-8"
    The stdout should include "template: valkey-cluster-scripts-template-"
    The stdout should include "template: valkey-cluster-config-template"
    The stdout should include "podManagementPolicy: Parallel"
    The stdout should include "withRole: primary"
    The stdout should include "isExclusive: true"
    The stdout should include "passwordConfig:"
    The stdout should include "initAccount: true"
    The stdout should include "name: VALKEY_DATA_DIR"
    The stdout should include "/scripts/ready.sh"
    The stdout should not include "tls:"
    The stdout should not include "accountProvision:"
    The stdout should not include "reconfigure:"
    The stdout should not include "metrics:"
    The stdout should not include "preCondition:"
    The stdout should not include "targetPodSelector: All"
    The stdout should not include "/scripts/valkey-cluster-"
  End

  lifecycle_contract() {
    render_addon cmpd-valkey-cluster | awk '
      /participatesInQuorum: true/ { quorum++ }
      /strategy: combined/ { combined++ }
      /requireAllComponentObjects: true/ { required++ }
      /^    [a-zA-Z]+:$/ { action=$1 }
      /targetPodSelector: Any/ { print action, "Any" }
      /^      timeoutSeconds:/ && (action=="postProvision:" || action=="memberJoin:" || action=="memberLeave:") { print action, "timeout", $2 }
      /maxRetries:/ { retries=$2 }
      /retryIntervalSeconds:/ { print action, retries, $2 }
      /name: CURRENT_POD_NAME/ && action=="postProvision:" { identity++ }
      /periodSeconds: 2$/ && action=="roleProbe:" { period++ }
      /timeoutSeconds: 2$/ && action=="roleProbe:" { timeout++ }
      END {print quorum, combined, required, identity, period, timeout}'
  }

  It "keeps only the supported release images for each Valkey 9 version"
    release_images() {
      render_addon cmpd-valkey-cluster | awk '
        /^kind: ComponentVersion/ {version=1}
        version && /^      images:$/ {release++; next}
        release && /^        [a-zA-Z-]+:/ {print $1}
      ' | LC_ALL=C sort -u
    }
    When call release_images
    The status should be success
    The stdout should eq "memberJoin:
memberLeave:
postProvision:
roleProbe:
switchover:
valkey-cluster:"
  End

  It "has one postProvision writer per shard and explicit action identity"
    When call lifecycle_contract
    The status should be success
    The stdout should eq "memberJoin: timeout 50
memberJoin: Any
memberJoin: 10 3
memberLeave: timeout 50
memberLeave: Any
memberLeave: 10 3
postProvision: timeout 30
postProvision: Any
postProvision: 20 5
2 2 2 1 1 1"
  End
End
