# shellcheck shell=sh

Describe 'Keeper ports and TLS'
  render_keeper() (
    chart=$(mktemp -d) || exit 1
    trap 'rm -f "$chart/templates/config.yaml" "$chart/Chart.yaml"; rmdir "$chart/templates" "$chart"' EXIT
    mkdir "$chart/templates"
    printf 'apiVersion: v2\nname: keeper-test\nversion: 1.0.0\n' > "$chart/Chart.yaml"
    # Evaluate the KubeBlocks Go template with Helm's Sprig functions.
    {
      printf 'apiVersion: v1\nkind: ConfigMap\ndata:\n  config: |\n{{- with .Values }}{{- $ := . }}\n'
      sed 's/^/    /' ../configs/ch_keeper_00_default_overrides.xml.tpl
      printf '\n{{- end }}\n  client: |\n{{- with .Values }}{{- $ := . }}\n'
      sed 's/^/    /' ../configs/00_default_overrides.xml.tpl
      printf '\n{{- end }}\n  cli: |\n{{- with .Values }}{{- $ := . }}\n'
      sed 's/^/    /' ../configs/client.xml.tpl
      printf '\n{{- end }}\n'
    } > "$chart/templates/config.yaml"
    tls=$1
    shift
    helm template test "$chart" --set-string "TLS_ENABLED=$tls" "$@" \
      --set-string ALL_SHARDS_POD_FQDN_LIST_0=ch0 \
      --set-string 'CH_KEEPER_POD_FQDN_LIST=a\,b\,c' --set-string KB_CLUSTER_NAME=test | ruby -ryaml -rrexml/document -e '
      data = YAML.load(STDIN.read).fetch("data")
      doc = REXML::Document.new(data.fetch("config"))
      keeper = doc.root.elements["keeper_server"]
      listeners = keeper.elements.to_a.select { |p| %w[tcp_port tcp_port_secure].include?(p.name) }
      puts listeners.map { |p| [p.name, p.attributes["from_env"]].join("=") }.join(",")
      raft = keeper.elements["raft_configuration"]
      puts raft.get_elements("secure").map(&:text).join(",")
      puts raft.get_elements("server/port").map { |p| p.attributes["from_env"] }.join(",")
      server = REXML::Document.new(data.fetch("client")).root
      nodes = server.get_elements("zookeeper/node")
      puts nodes.map { |n| n.elements["port"].attributes["from_env"] }.join(",")
      puts nodes.map { |n| n.elements["secure"]&.text || "0" }.join(",")
      puts keeper.elements["secure"]&.text || "0"
      [doc.root, server].each do |root|
        puts root.elements.to_a.select { |p| p.attributes["from_env"] && p.name.include?("port") }.map { |p| "#{p.name}=#{p.attributes["from_env"]}" }.sort.join(",")
      end
      peer = server.elements["remote_servers/default/shard/replica"]
      puts [peer.elements["port"].attributes["from_env"], peer.elements["secure"]&.text || "0"].join(",")
      cli = REXML::Document.new(data.fetch("cli")).root
      puts [cli.elements["port"]&.attributes&.fetch("from_env") || "default", cli.elements["secure"]&.text || "false"].join(",")
    '
  )

  Context 'without a Raft TLS setting'
    Parameters
      false tcp_port 0 http HTTP CLICKHOUSE_TCP_PORT CLICKHOUSE_KEEPER_TCP_PORT default
      true tcp_port_secure 1 https HTTPS CLICKHOUSE_TCP_SECURE_PORT CLICKHOUSE_KEEPER_TCP_TLS_PORT CLICKHOUSE_TCP_SECURE_PORT
    End
    It "defaults to plaintext Raft and selects matching client ports with TLS=$1"
      listeners="${4}_port=CLICKHOUSE_${5}_PORT,interserver_${4}_port=CLICKHOUSE_INTERSERVER_${5}_PORT,$2=$6"
      When call render_keeper "$1"
      The status should be success
      The line 1 should eq "$2=$7"
      The line 2 should eq 'false'
      The line 3 should eq 'CLICKHOUSE_KEEPER_RAFT_PORT,CLICKHOUSE_KEEPER_RAFT_PORT,CLICKHOUSE_KEEPER_RAFT_PORT'
      The line 4 should eq "$7,$7,$7"
      The line 5 should eq "$3,$3,$3"
      The line 6 should eq "$3"
      The line 7 should eq "$listeners"
      The line 8 should eq "$listeners"
      The line 9 should eq "$6,$3"
      The line 10 should eq "$8,$1"
    End
  End

  Context 'with an explicit Raft TLS setting'
    Parameters
      false false false CLICKHOUSE_KEEPER_RAFT_PORT
      false true  false CLICKHOUSE_KEEPER_RAFT_PORT
      true  false false CLICKHOUSE_KEEPER_RAFT_PORT
      true  true  true  CLICKHOUSE_KEEPER_RAFT_TLS_PORT
    End
    It "selects the Raft protocol and all peer ports with component TLS=$1 and Raft TLS=$2"
      When call render_keeper "$1" --set-string "KEEPER_RAFT_TLS_ENABLE=$2"
      The status should be success
      The line 2 should eq "$3"
      The line 3 should eq "$4,$4,$4"
    End
  End
End

Describe 'Keeper role probe'
  Parameters
    false 9181
    true 9281
  End
  It "probes port $2 with TLS=$1"
    When run bash -c 'TLS_ENABLED=$1; source ../scripts/common.sh; echo "$CLICKHOUSE_KEEPER_PORT"' bash "$1"
    The output should eq "$2"
    The status should be success
  End
End

Describe 'Keeper member join'
  join_keeper() {
    TLS_ENABLED=$1 KEEPER_RAFT_TLS_ENABLE=${4:-false} KB_JOIN_MEMBER_POD_NAME=keeper-2 KB_JOIN_MEMBER_POD_FQDN=keeper-2.local bash -c '
      find_leader() { echo a; }
      get_config() { printf "server.1=a:%s;participant;1\nserver.2=b:%s;participant;1\n" "$port1" "$port2"; }
      extract_ordinal_from_pod_name() { echo 2; }
      retry_keeper_operation() { echo "$1"; }
      port1=$1 port2=$2
      source <(sed -e "/^source /d" -e "s/set -exo/set -eo/" ../scripts/keeper-member-join.sh)
    ' bash "$2" "$3"
  }

  Context 'with consistent membership'
    Parameters
      false false 9234
      false true  9234
      true  false 9234
      true  true  9444
    End
    It "joins on $3 with component TLS=$1 and Raft TLS=$2"
      When call join_keeper "$1" "$3" "$3" "$2"
      The status should be success
      The output should include "server.3=keeper-2.local:$3;participant;1"
    End
  End

  Parameters
    9234 9444 false 9234
    9444 9444 false 9234
    9234 9234 true  9444
  End
  It "rejects incompatible membership ports $1 and $2"
    When call join_keeper true "$1" "$2" "$3"
    The status should be failure
    The stderr should include "does not match configured Raft port $4"
    The output should not include 'reconfig add'
  End
End
