# shellcheck shell=bash
# shellcheck disable=SC2034

Describe "Valkey cluster config template contract"
  cluster_tpl="../config/valkey-cluster-config.tpl"

  It "disables cross-shard migration but keeps cluster mode enabled"
    When call grep -E "^cluster-(enabled|allow-replica-migration) " "$cluster_tpl"
    The status should be success
    The stdout should eq "cluster-enabled yes
cluster-allow-replica-migration no"
  End

  It "leaves all data paths to the startup configuration"
    When call grep -E "^(dir|cluster-config-file|logfile|aclfile) " "$cluster_tpl"
    The status should be failure
  End

  It "requires full slot coverage (fail loudly on missing slots)"
    When call grep -E "^cluster-require-full-coverage yes" "${cluster_tpl}"
    The status should be success
    The stdout should include "cluster-require-full-coverage"
  End

  It "carries no replicaof directive (cluster manages intra-shard replication)"
    When call grep -iE "^replicaof|^slaveof" "${cluster_tpl}"
    The status should be failure
  End

  It "keeps the database-safe eviction default (noeviction)"
    When call grep -E "^maxmemory-policy noeviction$" "${cluster_tpl}"
    The status should be success
    The stdout should include "noeviction"
  End
End

Describe "server-start.sh behavior"
  Include ../cluster-scripts/server-start.sh

  setup_env() {
    start_tmp=$(mktemp -d "${TMPDIR:-/tmp}/valkey-cluster-start.XXXXXX")
    start_tmp=$(cd -P "${start_tmp}" && pwd -P)
    export CURRENT_POD_NAME="vk-shard-a1x-0"
    export CURRENT_POD_IP="10.0.0.11"
    export CURRENT_SHARD_POD_FQDN_LIST="vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local,vk-shard-a1x-1.vk-shard-a1x-headless.ns.svc.cluster.local"
    export SERVICE_PORT="6379"
    export VALKEY_DATA_DIR="${start_tmp}/data"
    mkdir -p "${VALKEY_DATA_DIR}"
    unset CLUSTER_BUS_PORT
    export VALKEY_DEFAULT_PASSWORD="example"
  }
  cleanup() {
    rm -rf "${start_tmp:-}"
    unset CURRENT_POD_NAME CURRENT_POD_IP CURRENT_SHARD_POD_FQDN_LIST SERVICE_PORT CLUSTER_BUS_PORT VALKEY_DEFAULT_PASSWORD VALKEY_DATA_DIR
  }
  Before "setup_env"
  After "cleanup"

  Describe "validate_required_env()"
    It "fails fast listing every missing required variable"
      unset CURRENT_POD_IP CURRENT_SHARD_POD_FQDN_LIST VALKEY_DATA_DIR
      When call validate_required_env
      The status should be failure
      The stderr should include "CURRENT_POD_IP"
      The stderr should include "CURRENT_SHARD_POD_FQDN_LIST"
      The stderr should include "VALKEY_DATA_DIR"
      The stderr should include "refusing to start"
    End

    It "refuses to start without the shared credential"
      unset VALKEY_DEFAULT_PASSWORD
      When call validate_required_env
      The status should be failure
      The stderr should include "VALKEY_DEFAULT_PASSWORD"
    End

    It "rejects a non-numeric SERVICE_PORT"
      export SERVICE_PORT="not-a-port"
      When call validate_required_env
      The status should be failure
      The stderr should include "SERVICE_PORT must be an integer in 1..65535"
    End

    It "passes with the full contract inputs"
      When call validate_required_env
      The status should be success
    End

    It "rejects a data directory at the filesystem root"
      export VALKEY_DATA_DIR="/"
      When call validate_required_env
      The status should be failure
      The stderr should include "must not be the filesystem root"
    End

    It "rejects dot segments in the data path"
      mkdir -p "${start_tmp}/other"
      export VALKEY_DATA_DIR="${start_tmp}/data/../other"
      When call validate_required_env
      The status should be failure
      The stderr should include "canonical path"
    End

    It "rejects a symlinked data path"
      mkdir -p "${start_tmp}/real-data"
      ln -s "${start_tmp}/real-data" "${start_tmp}/linked-data"
      export VALKEY_DATA_DIR="${start_tmp}/linked-data"
      When call validate_required_env
      The status should be failure
      The stderr should include "canonical path"
    End

    It "rejects SERVICE_PORT=0 (out of 1..65535)"
      export SERVICE_PORT="0"
      When call validate_required_env
      The status should be failure
      The stderr should include "must be an integer in 1..65535"
    End

    It "rejects a non-numeric CLUSTER_BUS_PORT"
      export CLUSTER_BUS_PORT="abc"
      When call validate_required_env
      The status should be failure
      The stderr should include "CLUSTER_BUS_PORT must be an integer in 1..65535"
    End

    It "rejects CLUSTER_BUS_PORT above 65535"
      export CLUSTER_BUS_PORT="70000"
      When call validate_required_env
      The status should be failure
      The stderr should include "1..65535"
    End
  End

  Describe "resolve_self_fqdn()"
    It "resolves this pod's FQDN from the KB-provided shard list"
      When call resolve_self_fqdn
      The status should be success
      The stdout should equal "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local"
    End

    It "fails when the pod is absent from the shard list (no guessing)"
      export CURRENT_POD_NAME="vk-shard-zzz-9"
      When call resolve_self_fqdn
      The status should be failure
      The stderr should include "not found in CURRENT_SHARD_POD_FQDN_LIST"
    End
  End

  Describe "build_cluster_conf()"
    conf_setup() {
      tmpdir=$(mktemp -d)
      export VALKEY_CONF_DIR="${tmpdir}/etc-valkey"
      export VALKEY_ACL_FILE="${tmpdir}/data/users.acl"
      mkdir -p "${tmpdir}/data"
    }
    conf_cleanup() {
      rm -rf "${tmpdir}"
      unset VALKEY_CONF_DIR VALKEY_ACL_FILE
    }
    Before "conf_setup"
    After "conf_cleanup"

    Context "data mount"
      Parameters
        /data
        /mnt/valkey
      End
      It "writes all four effective paths for $1 after the static include"
        VALKEY_DATA_DIR=$1
        unset VALKEY_ACL_FILE
        # Exercise the rendered absolute paths without touching the host mount.
        build_acl_file() { [ "$1" = "$VALKEY_DATA_DIR/users.acl" ]; }
        effective_paths() {
          local file
          file=$(build_cluster_conf node.test) || return 1
          awk '/^include / {included=1}
            /^(dir|cluster-config-file|logfile|aclfile) / {
              if (!included) exit 1
              gsub(/"/, ""); print
            }' "$file" | LC_ALL=C sort
        }
        When call effective_paths
        The status should be success
        The stdout should eq "aclfile $1/users.acl
cluster-config-file $1/nodes.conf
dir $1
logfile $1/running.log"
      End
    End

    It "writes the default ACL on the actual data volume"
      unset VALKEY_ACL_FILE
      When call build_cluster_conf node.test
      The status should be success
      The stdout should eq "$VALKEY_CONF_DIR/valkey.conf"
      The file "$VALKEY_DATA_DIR/users.acl" should be exist
    End

    It "recreates only one default ACL line across restarts"
      build_cluster_conf node.test >/dev/null
      build_cluster_conf node.test >/dev/null
      When call grep -c "^user default " "$VALKEY_ACL_FILE"
      The status should be success
      The stdout should eq "1"
    End

    It "renders the announce trio and derives the bus port from SERVICE_PORT"
      conf_file=$(build_cluster_conf "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local")
      When call cat "${conf_file}"
      The status should be success
      The stdout should include "include /etc/conf/valkey.conf"
      The stdout should include "port 6379"
      The stdout should include "cluster-port 16379"
      The stdout should include "cluster-announce-ip 10.0.0.11"
      The stdout should include "cluster-announce-hostname vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local"
      The stdout should include "cluster-preferred-endpoint-type hostname"
    End

    It "materializes the per-node ACL file and master auth when a password is set"
      export VALKEY_DEFAULT_PASSWORD="s3cret"
      conf_file=$(build_cluster_conf "vk-shard-a1x-0.vk-shard-a1x-headless.ns.svc.cluster.local")
      When call cat "${conf_file}"
      The status should be success
      The stdout should include "aclfile \"${VALKEY_ACL_FILE}\""
      The stdout should include "masteruser default"
      The stdout should not include "protected-mode no"
      The file "${VALKEY_ACL_FILE}" should be exist
      The contents of file "${VALKEY_ACL_FILE}" should include "user default on #"
    End
  End

  Describe "peer address refresh"
    Include ../cluster-scripts/roster.sh
    setup_refresh() {
      calls=$start_tmp/calls
      meets=$start_tmp/meets
      : > "$meets"
      ADDRESS_REFRESH_BUDGET=20
      scenario=restart
      tick=0
      mock_peer_count=1
      unset CURRENT_SHARD_POD_FQDN_LIST
    }
    Before 'setup_refresh'
    sleep() {
      echo "sleep $1" >> "$calls"
      tick=$((tick + 1))
      SECONDS=$((SECONDS + $1))
      # Simulate a load longer than the entire post-PONG budget.
      if [ "$1" = 1 ]; then SECONDS=$((SECONDS + 30)); fi
    }
    getent() {
      echo "$*" >> "$calls"
      [[ "$1" == ahosts && "$2" == peer*.svc ]] || return 1
      local n=${2#peer}
      n=${n%.svc}
      case "$scenario:$tick" in
        dns:0) return 1 ;;
        stale:0) echo "10.0.0.$n STREAM"; return ;;
        ipv6:*) echo "10.1.0.$n STREAM"; echo "fd00::$n STREAM"; return ;;
      esac
      echo "fd00::$n STREAM"
      if [ "$scenario" = multi ]; then echo "10.2.0.$n STREAM"; fi
      echo "10.1.0.$n STREAM"
    }
    local_nodes() {
      local n addr flags parent
      if [[ "$scenario:$tick" == malformed:0 ]]; then echo ERR; return; fi
      if [[ "$scenario" == reset && -e "$start_tmp/checked" ]]; then
        echo "new :0@0 myself,master - 0 0 0 connected"
        return
      fi
      echo "self $CURRENT_POD_IP:6379@16379,self.svc myself,master - 0 0 1 connected 0-5460"
      if [ "$scenario" = skip ]; then
        echo "tmp 10.0.0.9:6379@16379,peer9.svc handshake - 0 0 1 connected"
        echo "unknown 10.0.0.8:6379@16379 master - 0 0 1 connected"
      fi
      for ((n=1; n<=mock_peer_count; n++)); do
        if [[ "$scenario" == forget && -e "$start_tmp/checked" && $n == 1 ]]; then continue; fi
        addr="10.0.0.$n:6379@16379"
        flags=master
        parent=-
        if (( n == 3 )); then flags=slave; parent=self; fi
        if (( n > 3 )); then flags=slave; parent=id$((n-3)); fi
        if [[ "$scenario" == noaddr && ! -e "$start_tmp/met-$n" ]]; then addr=:0@0; flags=master,noaddr; fi
        if [ "$scenario" = ipv6 ]; then addr="fd01::$n:6379@16379"; fi
        if [[ -e "$start_tmp/met-$n" || "$scenario" == multi || ( "$scenario" == one && $n != 1 ) ]]; then
          addr="10.1.0.$n:6379@16379"
          if [ "$scenario" = ipv6 ]; then addr="fd00::$n:6379@16379"; fi
        fi
        echo "id$n $addr,peer$n.svc,aux=x $flags $parent 0 0 2 disconnected"
      done
    }
    command_on() {
      echo "$*" >> "$calls"
      case "$*" in
        "127.0.0.1 PING")
          if [[ "$scenario:$tick" == loading:0 ]]; then echo LOADING; else printf 'PONG\r\n'; fi ;;
        "127.0.0.1 CLUSTER NODES") local_nodes ;;
        "127.0.0.1 CLUSTER INFO")
          local state=ok
          if [[ "$scenario:$tick" == multi:0 ]]; then state=fail; fi
          printf 'cluster_state:%s\ncluster_slots_assigned:16384\ncluster_known_nodes:%s\n' "$state" "$((mock_peer_count+1))" ;;
        *" CLUSTER MYID")
          touch "$start_tmp/checked"
          if [[ "$scenario:$tick" == down:0 ]]; then return 1; fi
          if [[ "$scenario" == mismatch || $1 == 10.0.0.* ]]; then echo stranger; return; fi
          printf 'id%s\r\n' "${1##*[.:]}" ;;
        "127.0.0.1 CLUSTER MEET "*)
          echo "$4 $5 $6" >> "$meets"
          touch "$start_tmp/met-${4##*[.:]}"
          if [ "$scenario" = deadline ]; then SECONDS=$((SECONDS + ADDRESS_REFRESH_BUDGET)); fi
          echo OK ;;
        *) return 1 ;;
      esac
    }

    Context "restart"
      Parameters
        2 1
        5 2
      End
      It "refreshes all other members of 3 shards with $2 Pods each"
        mock_peer_count=$1
        expected=$(for ((i=1; i<=mock_peer_count; i++)); do echo "10.1.0.$i 6379 16379"; done)
        When call refresh_peer_addresses
        The status should be success
        The stdout should eq ""
        The stderr should eq ""
        The contents of file "$meets" should eq "$expected"
        The contents of file "$calls" should include "10.1.0.$1 CLUSTER MYID"
        The contents of file "$calls" should not include "$VALKEY_DEFAULT_PASSWORD"
      End
    End
    Context "one changed IP"
      Parameters
        one
        malformed
        dns
        down
        stale
      End
      It "retries safely and refreshes only the changed peer ($1)"
        scenario=$1
        if [ "$1" = one ]; then mock_peer_count=5; fi
        When call refresh_peer_addresses
        The status should be success
        The contents of file "$meets" should eq "10.1.0.1 6379 16379"
        The contents of file "$calls" should include "sleep 2"
      End
    End
    It "starts the budget only after loading finishes"
      scenario=loading
      When call refresh_peer_addresses
      The status should be success
      The contents of file "$calls" should include "127.0.0.1 PING
sleep 1
127.0.0.1 PING
127.0.0.1 CLUSTER NODES"
      The contents of file "$meets" should eq "10.1.0.1 6379 16379"
    End
    It "uses configured ports even for an empty noaddr endpoint"
      scenario=noaddr
      SERVICE_PORT=6380
      CLUSTER_BUS_PORT=17000
      When call refresh_peer_addresses
      The status should be success
      The contents of file "$meets" should eq "10.1.0.1 6380 17000"
    End
    It "preserves IPv6 addresses and selects the Pod IP family"
      scenario=ipv6
      CURRENT_POD_IP=fd00::11
      When call refresh_peer_addresses
      The status should be success
      The contents of file "$meets" should eq "fd00::1 6379 16379"
    End
    It "checks the recorded address anywhere in DNS and waits for cluster_state ok"
      scenario=multi
      When call refresh_peer_addresses
      The status should be success
      The contents of file "$calls" should include "10.1.0.1 CLUSTER MYID"
      The contents of file "$calls" should include "sleep 2"
      The contents of file "$meets" should eq ""
    End
    Context "membership changes after MYID"
      Parameters
        forget
        reset
      End
      It "never meets a removed peer after $1"
        scenario=$1
        When call refresh_peer_addresses
        The status should be success
        The file "$start_tmp/checked" should be exist
        The contents of file "$meets" should eq ""
      End
    End
    It "logs once at the deadline without meeting an IP reused by a stranger"
      scenario=mismatch
      ADDRESS_REFRESH_BUDGET=4
      When call refresh_peer_addresses
      The status should be failure
      The lines of stderr should eq 1
      The stderr should include "action=server-start phase=address-refresh"
      The stderr should not include "$VALKEY_DEFAULT_PASSWORD"
      The stdout should eq ""
      The contents of file "$calls" should include "sleep 2"
      The contents of file "$meets" should eq ""
    End
    It "stops between peers when the deadline expires mid-round"
      scenario=deadline
      mock_peer_count=2
      When call refresh_peer_addresses
      The status should be failure
      The stderr should include "phase=address-refresh"
      The contents of file "$calls" should not include "ahosts peer2.svc"
      The contents of file "$meets" should eq "10.1.0.1 6379 16379"
    End
    Context "no named peers"
      Parameters
        self
        skip
      End
      It "leaves provisioning alone with self or transient rows ($1)"
        scenario=$1
        mock_peer_count=0
        When call refresh_peer_addresses
        The status should be success
        The contents of file "$calls" should eq "127.0.0.1 PING
127.0.0.1 CLUSTER NODES"
      End
    End
  End
End
