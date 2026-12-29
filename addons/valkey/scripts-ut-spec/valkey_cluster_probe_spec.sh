# shellcheck shell=bash
# shellcheck disable=SC2034

Describe 'Valkey Cluster local probes'
  Include ../cluster-scripts/check-role.sh
  Include ../cluster-scripts/ready.sh

  setup_probe() {
    SERVICE_PORT=6380
    VALKEY_DEFAULT_PASSWORD=example
    sample=$(mktemp)
    pong=PONG
    nodes=""
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-1.h
    peer="p 10.0.0.1:6380@16380,a-1.h master - 0 0 19 connected 0-5460"
  }
  cleanup_probe() { rm -f "$sample"; }
  Before 'setup_probe'
  After 'cleanup_probe'

  valkey-cli() {
    case "$*" in
      *" PING") echo "$pong" ;;
      *" CLUSTER NODES") echo nodes >> "$sample"; printf '%s\r\n' "$nodes"; return "${nodes_rc:-0}" ;;
      *) echo "unexpected probe call" >&2; return 1 ;;
    esac
  }

  Context "input cases"
    Parameters
      isolated 's addr myself,master - 0 0 0 connected'
      met 's addr myself,master - 0 0 4 connected\np addr master - 0 0 5 connected 1-10'
      joining 's addr myself,master - 0 0 7 connected [1-<-p]'
      drained 's addr myself,master - 0 0 15 connected [123->-p]'
      empty_parent 's addr myself,slave p 0 0 2 connected\np 10.0.0.1:6380@16380,a-1.h master - 0 0 8 connected'
      missing_parent 's addr myself,slave p 0 0 3 connected'
      handshake 's addr myself,slave p 0 0 3 connected\np addr master,handshake - 0 0 1 connected 77'
      noaddr 's addr myself,slave p 0 0 3 connected\np addr master,noaddr - 0 0 9 connected 77'
      no_self 's addr master - 0 0 2 connected 1'
      ambiguous 's addr myself,master - 0 0 4 connected 8\nt addr myself,master - 0 0 5 connected 9'
      mixed_flags 's addr myself,master,nofailover,slave - 0 0 21 connected 0-1'
      invalid_flags 's addr myself,notmaster - 0 0 2 connected 1'
      malformed_epoch 's addr myself,master - 0 0 -1 connected 1'
      overflow 's addr myself,master - 0 0 18446744073709551616 connected 1'
      invalid_parent 's addr myself,slave p 0 0 3 connected\np 10.0.0.1:6380@16380,a-1.h master - 0 0 nan connected 1'
      bad_range 's addr myself,master - 0 0 2 connected 16-4'
      out_of_range 's addr myself,master - 0 0 2 connected 16384'
      loading 'LOADING data'
    End
    It "fails without publishing a role for $1"
      printf -v nodes '%b' "$2"
      When call probe_cluster_role
      The status should be failure
      The stdout should eq ""
      The stderr should include "retry_safe=yes"
      The contents of file "$sample" should eq "nodes"
    End
  End

  It "rejects a failed query even if the CLI emitted a partial view"
    nodes='s addr myself,master - 0 0 2 connected 3'
    nodes_rc=1
    When call probe_cluster_role
    The status should be failure
    The stdout should eq ""
    The stderr should include "phase="
  End

  Context "input cases"
    Parameters
      0 0
      9 '0-5460'
      9223372036854775808 '16383'
      18446744073709551615 '[1-<-a] 12 13-20'
    End
    It "reports a slot owner with uint64 epoch $1"
      nodes="s addr myself,master - 0 0 $1 connected $2"
      When call probe_cluster_role
      The status should be success
      The stdout should eq "primary $1"
      The contents of file "$sample" should eq "nodes"
    End
  End

  Context "input cases"
    Parameters
      master connected
      master,fail disconnected
      'master,fail?' connected
    End
    It "takes the epoch from the slot owner during $1"
      CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-1.h
      nodes="s addr myself,slave p 0 0 77 connected
  p 10.0.0.1:6379@16379,a-0.h $1 - 0 0 21 $2 10-15"
      When call probe_cluster_role
      The status should be success
      The stdout should eq "secondary 21"
      The contents of file "$sample" should eq "nodes"
    End
  End

  Context "cross-shard replica"
    Parameters
      probe_cluster_role
      check_ready
    End
    It "rejects a foreign parent during $1 without publishing a role"
      CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-1.h
      nodes="s addr myself,slave p 0 0 4 connected
p 10.0.0.3:6379@16379,b-0.h master - 0 0 24 connected 1-5"
      When call "$1"
      The status should be failure
      The stdout should eq ""
      The stderr should include "phase=cross-shard"
      The contents of file "$sample" should eq "nodes"
    End
  End

  It "keeps a missing hostname distinct from a confirmed foreign parent"
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-1.h
    nodes="s addr myself,slave p 0 0 4 connected
p 10.0.0.3:6379@16379 master - 0 0 24 connected 1-5"
    When call probe_cluster_role
    The status should be failure
    The stderr should include "phase=parent"
    The stdout should eq ""
  End

  Context "two-pod roster after a third pod takes over"
    setup_shard() {
      domain=vk-shard-a-headless.demo.svc.cluster.local
      CURRENT_SHARD_POD_FQDN_LIST="vk-shard-a-0.$domain,vk-shard-a-1.$domain"
      replica="old 10.0.0.1:6379@16379,vk-shard-a-0.$domain myself,slave new 0 0 4 connected"
    }
    Before 'setup_shard'

    Context "new primary in the same shard"
      Parameters
        probe_cluster_role 'secondary 24'
        check_ready ''
      End
      It "accepts the new same-shard primary during $1 with one snapshot"
        nodes="$replica
new 10.0.0.3:6379@16379,vk-shard-a-2.$domain,aux=1 master - 0 0 24 connected 1-5"
        When call "$1"
        The status should be success
        The stdout should eq "$2"
        The stderr should eq ""
        The contents of file "$sample" should eq "nodes"
      End
    End

    Context "foreign and unidentifiable parents"
      Parameters
        cross-shard '10.0.0.3:6379@16379,vk-shard-b-0.vk-shard-b-headless.demo.svc.cluster.local'
        cross-shard '10.0.0.3:6379@16379,vk-shard-a-2.vk-shard-ab-headless.demo.svc.cluster.local'
        cross-shard '10.0.0.3:6379@16379,vk-shard-a-2.vk-shard-a-headless.other.svc.cluster.local'
        cross-shard '10.0.0.3:6379@16379,vk-shard-a-2.vk-shard-a-headless.demo.svc.cluster.local.extra'
        cross-shard '10.0.0.3:6379@16379,vk-shard-ab-2.vk-shard-a-headless.demo.svc.cluster.local'
        cross-shard '10.0.0.3:6379@16379,vk-shard-a-x.vk-shard-a-headless.demo.svc.cluster.local'
        parent '10.0.0.3:6379@16379'
        parent '10.0.0.3:6379@16379,10.0.0.3'
        parent '[fd00::3]:6379@16379'
        parent '10.0.0.3:6379@16379,,aux=1'
        parent '10.0.0.3:6379@16379,vk-shard-a-2'
        parent '10.0.0.3:6379@16379,vk-shard-a-2..svc.cluster.local'
        parent '10.0.0.3:6379@16379,vk-shard-a-2.bad_name.local'
        parent '10.0.0.3:6379@16379,vk-shard-a-2.vk-shard-a-headless.demo.svc.cluster.local:bad'
      End
      It "reports phase=$1 without publishing a role for $2"
        nodes="$replica
new $2 master - 0 0 24 connected 1-5"
        When call probe_cluster_role
        The status should be failure
        The stdout should eq ""
        The stderr should include "phase=$1 "
        The contents of file "$sample" should eq "nodes"
      End
      It "fails readiness with phase=$1 for $2"
        nodes="$replica
new $2 master - 0 0 24 connected 1-5"
        When call check_ready
        The status should be failure
        The stdout should eq ""
        The stderr should include "phase=$1 "
        The contents of file "$sample" should eq "nodes"
      End
    End

    Context "new parent still needs authoritative slots and epoch"
      Parameters
        24 '[1-<-from]'
        18446744073709551616 '1-5'
      End
      It "does not report a role with epoch $1 and slots $2"
        nodes="$replica
new 10.0.0.3:6379@16379,vk-shard-a-2.$domain master - 0 0 $1 connected $2"
        When call probe_cluster_role
        The status should be failure
        The stdout should eq ""
        The stderr should include "phase=role "
        The contents of file "$sample" should eq "nodes"
      End
    End

    Context "local identity from the same snapshot"
      Parameters
        '10.0.0.1:6379@16379,vk-shard-a-0.vk-shard-a-headless.demo.svc.cluster.local'
        'vk-shard-a-0.vk-shard-a-headless.demo.svc.cluster.local:6379@16379'
      End
      It "uses the local FQDN from $1 if the roster is missing"
        unset CURRENT_SHARD_POD_FQDN_LIST
        nodes="old $1 myself,slave new 0 0 4 connected
new 10.0.0.3:6379@16379,vk-shard-a-2.$domain master - 0 0 24 connected 1-5"
        When call probe_cluster_role
        The status should be success
        The stdout should eq "secondary 24"
        The contents of file "$sample" should eq "nodes"
      End
    End

    Context "unusable parent identity"
      Parameters
        probe_cluster_role
        check_ready
      End
      It "does not treat a noaddr row as a foreign shard during $1"
        nodes="$replica
new :0@0 master,noaddr - 0 0 24 disconnected 1-5"
        When call "$1"
        The status should be failure
        The stdout should eq ""
        The stderr should include "phase=parent "
        The contents of file "$sample" should eq "nodes"
      End
    End

    It "does not accept an arbitrary parent without a local identity"
      unset CURRENT_SHARD_POD_FQDN_LIST
      nodes="old 10.0.0.1:6379@16379 myself,slave new 0 0 4 connected
new 10.0.0.3:6379@16379,vk-shard-a-2.$domain master - 0 0 24 connected 1-5"
      When call probe_cluster_role
      The status should be failure
      The stdout should eq ""
      The stderr should include "phase=parent"
      The contents of file "$sample" should eq "nodes"
    End
  End

  It "accepts the demoted old primary under its same-shard successor"
    CURRENT_SHARD_POD_FQDN_LIST=a-0.h,a-1.h,a-2.h
    nodes="old 10.0.0.1:6379@16379,a-0.h myself,slave new 0 0 4 connected
new 10.0.0.2:6379@16379,a-1.h,aux=1 master - 0 0 24 connected 1-5"
    When call probe_cluster_role
    The status should be success
    The stdout should eq "secondary 24"
    The contents of file "$sample" should eq "nodes"
  End

  It "keeps the former primary's stale epoch until demotion to the new epoch"
    replay() {
      nodes="s addr myself,master - 0 0 5 connected 0-20"
      probe_cluster_role && echo
      nodes="$peer
s addr myself,slave p 0 0 5 connected"
      probe_cluster_role
    }
    When call replay
    The status should be success
    The stdout should eq "primary 5
secondary 19"
  End

  It "is ready on a local slot owner despite a remote pfail"
    nodes="s addr myself,master - 0 0 5 connected 0-20
r addr master,fail? - 0 0 7 disconnected 21-40"
    When call check_ready
    The status should be success
    The stdout should eq ""
  End

  It "is ready on a replica bound to a slot owner"
    nodes="$peer
s addr myself,slave p 0 0 77 connected"
    When call check_ready
    The status should be success
  End

  Context "input cases"
    Parameters
      PONG 's addr myself,master - 0 0 7 connected'
      PONG 's addr myself,slave absent 0 0 77 connected'
      LOADING 's addr myself,master - 0 0 7 connected 5'
      NOAUTH 's addr myself,master - 0 0 7 connected 5'
    End
    It "rejects incomplete local readiness ($1, $2)"
      pong=$1
      nodes=$2
      When call check_ready
      The status should be failure
      The stderr should include "retry_safe=yes"
    End
  End
End
