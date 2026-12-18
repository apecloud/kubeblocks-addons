# shellcheck shell=sh

Describe "Component update strategies"
  render_strategies() {
    helm template "$1" "${SHELLSPEC_CWD:?}/addons/$1" --show-only "templates/$2.yaml" | ruby -ryaml -e '
      definitions = YAML.load_stream(STDIN.read).compact
      abort "no definitions rendered" if definitions.empty?
      strategies = definitions.map do |definition|
        spec = definition.fetch("spec")
        strategy = spec.fetch("updateStrategy")
        if strategy == "OrderedParallel"
          roles = spec.fetch("roles").sort_by { |r| r.fetch("updatePriority") }
          names = roles.map { |r| r.fetch("name") }
          unless [%w[secondary primary], %w[slave master]].include?(names) &&
              roles.first["updatePriority"] < roles.last["updatePriority"] &&
              roles.all? { |r| r.fetch("participatesInQuorum") == false }
            abort "unexpected role ordering or quorum membership in #{definition.dig("metadata", "name")}"
          end
        end
        strategy
      end
      puts strategies.uniq
    '
  }

  Parameters
    mysql cmpd-mysql57 OrderedParallel
    mysql cmpd-mysql80 OrderedParallel
    mysql cmpd-mysql84 OrderedParallel
    mysql cmpd-mysql57-orc OrderedParallel
    mysql cmpd-mysql80-orc OrderedParallel
    mysql cmpd-mysql80-mgr BestEffortParallel
    mysql cmpd-mysql84-mgr BestEffortParallel
    mysql cmpd-proxysql BestEffortParallel
    mariadb cmpd-replication OrderedParallel
    mariadb cmpd-galera Serial
    postgresql cmpd OrderedParallel
    vanilla-postgresql cmpd-12 OrderedParallel
    vanilla-postgresql cmpd-14 OrderedParallel
    vanilla-postgresql cmpd-15 OrderedParallel
    redis cmpd-redis OrderedParallel
    redis cmpd-redis-cluster OrderedParallel
    redis cmpd-redis-sentinel BestEffortParallel
    redis shardingdefinition Parallel
    falkordb cmpd-falkordb OrderedParallel
    falkordb cmpd-falkordb-cluster OrderedParallel
    falkordb cmpd-falkordb-sentinel BestEffortParallel
    falkordb shardingdefinition Parallel
    valkey cmpd OrderedParallel
    valkey cmpd-valkey-sentinel BestEffortParallel
    rocketmq cmpd-broker OrderedParallel
    rocketmq sharding-definition Parallel
  End

  It "uses $3 for all versions in $1/$2"
    When call render_strategies "$1" "$2"
    The status should be success
    The output should eq "$3"
  End
End
