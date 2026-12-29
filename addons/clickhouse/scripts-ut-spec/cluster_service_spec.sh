# shellcheck shell=bash

Describe 'ClickHouse cluster services'
  chart=../../../addons-cluster/clickhouse

  build_cluster_dependencies() {
    helm dependency build --skip-refresh "$chart" >/dev/null
  }
  BeforeAll 'build_cluster_dependencies'

  service_types() {
    local rendered
    rendered=$(helm template clickhouse "$chart" --show-only templates/cluster.yaml "$@") || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      spec = YAML.load(STDIN.read).fetch("spec")
      components = spec.fetch("shardings").map { |s| s.fetch("template") } + Array(spec["componentSpecs"])
      components.each do |component|
        service = component.fetch("services").find { |s| s["name"] == "default" }
        puts "#{component.fetch("name")}=#{service.fetch("serviceType")}"
      end
    '
  }

  It 'defaults to ClusterIP for shards and Keeper'
    When call service_types
    The status should be success
    The line 1 should eq 'clickhouse=ClusterIP'
    The line 2 should eq 'ch-keeper=ClusterIP'
  End

  It 'enables NodePort for shards and Keeper together'
    When call service_types --set nodePortEnabled=true
    The status should be success
    The line 1 should eq 'clickhouse=NodePort'
    The line 2 should eq 'ch-keeper=NodePort'
  End

  It 'keeps standalone ClickHouse internal when explicitly disabled'
    When call service_types --set mode=standalone,nodePortEnabled=false
    The status should be success
    The output should eq 'clickhouse=ClusterIP'
  End

  It 'exposes only ClickHouse with external ZooKeeper'
    When call service_types --set mode=withZookeeper,zookeeper.primary.cluster=zk,nodePortEnabled=true
    The status should be success
    The output should eq 'clickhouse=NodePort'
  End
End
