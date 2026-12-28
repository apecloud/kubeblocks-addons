# shellcheck shell=sh

Describe 'Keeper Raft transport'
  render_keeper() (
    chart=$(mktemp -d) || exit 1
    trap 'rm -f "$chart/templates/config.yaml" "$chart/Chart.yaml"; rmdir "$chart/templates" "$chart"' EXIT
    mkdir "$chart/templates"
    printf 'apiVersion: v2\nname: keeper-test\nversion: 1.0.0\n' > "$chart/Chart.yaml"
    # Evaluate the KubeBlocks Go template with Helm's Sprig functions.
    {
      printf 'apiVersion: v1\nkind: ConfigMap\ndata:\n  config: |\n{{- with .Values }}{{- $ := . }}\n'
      sed 's/^/    /' ../configs/ch_keeper_00_default_overrides.xml.tpl
      printf '\n{{- end }}\n'
    } > "$chart/templates/config.yaml"
    tls=$1
    mode=$2
    if [ "$mode" = unset ]; then
      annotation='cluster.metadata.name=test'
    else
      annotation="cluster.metadata.annotations.clickhouse\\.kubeblocks\\.io/keeper-raft-tls=$mode"
    fi
    helm template test "$chart" --set-string "TLS_ENABLED=$tls" \
      --set-string 'CH_KEEPER_POD_FQDN_LIST=a\,b\,c' --set-string "$annotation" | ruby -ryaml -rrexml/document -e '
      doc = REXML::Document.new(YAML.load(STDIN.read).fetch("data").fetch("config"))
      keeper = doc.root.elements["keeper_server"]
      puts keeper.elements["tcp_port_secure"] ? "tls" : "plain"
      raft = keeper.elements["raft_configuration"]
      puts raft.elements["secure"]&.text || "false"
      puts raft.get_elements("server/port").map { |p| p.attributes["from_env"] }.join(",")
    '
  )

  Parameters
    false unset plain false CLICKHOUSE_KEEPER_RAFT_PORT
    true unset tls true CLICKHOUSE_KEEPER_RAFT_TLS_PORT
    true false tls false CLICKHOUSE_KEEPER_RAFT_PORT
    false false plain false CLICKHOUSE_KEEPER_RAFT_PORT
  End
  It "renders client TLS=$1 with Raft override=$2"
    When call render_keeper "$1" "$2"
    The status should be success
    The line 1 should eq "$3"
    The line 2 should eq "$4"
    The line 3 should eq "$5,$5,$5"
  End
End

Describe 'Keeper member join'
  join_keeper() {
    TLS_ENABLED=true KB_JOIN_MEMBER_POD_NAME=keeper-2 KB_JOIN_MEMBER_POD_FQDN=keeper-2.local bash -c '
      find_leader() { echo a; }
      get_config() { printf "server.1=a:%s;participant;1\nserver.2=b:%s;participant;1\n" "$port1" "$port2"; }
      extract_ordinal_from_pod_name() { echo 2; }
      retry_keeper_operation() { echo "$1"; }
      port1=$1 port2=$2
      source <(sed -e "/^source /d" -e "s/set -exo/set -eo/" ../scripts/keeper-member-join.sh)
    ' bash "$1" "$2"
  }

  Context 'with consistent membership'
    Parameters
      9234
      9444
    End
    It "joins using the membership port $1 with TLS clients"
      When call join_keeper "$1" "$1"
      The status should be success
      The output should include "server.3=keeper-2.local:$1;participant;1"
    End
  End

  It 'rejects ambiguous membership ports'
    When call join_keeper 9234 9444
    The status should be failure
    The stderr should include 'Expected one common Raft port'
    The output should not include 'reconfig add'
  End
End
