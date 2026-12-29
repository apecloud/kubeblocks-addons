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
    helm template test "$chart" --set-string "TLS_ENABLED=$tls" \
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
      puts [cli.elements["port"].attributes["from_env"], cli.elements["secure"]&.text || "false"].join(",")
    '
  )

  Parameters
    false tcp_port 0 http
    true tcp_port_secure 1 https
  End
  It "keeps Raft plaintext and both ports stable with client TLS=$1"
    When call render_keeper "$1"
    The status should be success
    The line 1 should eq "$2=CLICKHOUSE_KEEPER_TCP_PORT"
    The line 2 should eq 'false'
    The line 3 should eq 'CLICKHOUSE_KEEPER_RAFT_PORT,CLICKHOUSE_KEEPER_RAFT_PORT,CLICKHOUSE_KEEPER_RAFT_PORT'
    The line 4 should eq 'CLICKHOUSE_KEEPER_TCP_PORT,CLICKHOUSE_KEEPER_TCP_PORT,CLICKHOUSE_KEEPER_TCP_PORT'
    The line 5 should eq "$3,$3,$3"
    The line 6 should eq "$3"
    The line 7 should eq "${4}_port=CLICKHOUSE_HTTP_PORT,interserver_${4}_port=CLICKHOUSE_INTERSERVER_HTTP_PORT,$2=CLICKHOUSE_TCP_PORT"
    The line 8 should eq "${4}_port=CLICKHOUSE_HTTP_PORT,interserver_${4}_port=CLICKHOUSE_INTERSERVER_HTTP_PORT,$2=CLICKHOUSE_TCP_PORT"
    The line 9 should eq "CLICKHOUSE_TCP_PORT,$3"
    The line 10 should eq "CLICKHOUSE_TCP_PORT,$1"
  End
End

Describe 'Keeper role probe'
  Parameters
    false
    true
  End
  It "probes port 9181 with TLS=$1"
    When run bash -c 'TLS_ENABLED=$1; source ../scripts/common.sh; echo "$CLICKHOUSE_KEEPER_PORT"' bash "$1"
    The output should eq 9181
    The status should be success
  End
End

Describe 'Keeper member join'
  join_keeper() {
    TLS_ENABLED=$1 KB_JOIN_MEMBER_POD_NAME=keeper-2 KB_JOIN_MEMBER_POD_FQDN=keeper-2.local bash -c '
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
      false
      true
    End
    It "joins on 9234 with TLS=$1"
      When call join_keeper "$1" 9234 9234
      The status should be success
      The output should include "server.3=keeper-2.local:9234;participant;1"
    End
  End

  Parameters
    9234 9444
    9444 9444
  End
  It "rejects incompatible membership ports $1 and $2"
    When call join_keeper true "$1" "$2"
    The status should be failure
    The stderr should include 'does not match configured Raft port 9234'
    The output should not include 'reconfig add'
  End
End
