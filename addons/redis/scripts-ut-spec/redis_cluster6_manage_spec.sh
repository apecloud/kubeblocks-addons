# shellcheck shell=bash
# shellcheck disable=SC2034

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "redis_cluster6_manage_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Redis Cluster6 Manage Script Tests"
  Include $common_library_file
  Include ../redis-cluster-scripts/redis-cluster-common.sh
  Include ../redis-cluster-scripts/redis-cluster6-manage.sh

  init() {
    ut_mode="true"
  }
  BeforeAll "init"

  cleanup() {
    rm -f $common_library_file
  }
  AfterAll 'cleanup'

  Describe "Redis 5/6 announce addresses"
    It "resolves the actual pod IP in default mode"
      redis_config_get() {
        [[ $1 == redis-shard-a-1.svc && $2 == 6380 && $4 == "config get cluster-announce-ip" ]] || return 1
        printf 'cluster-announce-ip\n10.0.0.2\n'
      }
      SERVICE_PORT=6380
      When call get_pod_announce_endpoint redis-shard-a-1.svc
      The status should be success
      The output should eq "10.0.0.2:6380"
    End

    It "rejects an unavailable announce IP"
      redis_config_get() { return 1; }
      When call get_pod_announce_endpoint redis-shard-a-1.svc
      The status should eq 1
      The output should be blank
    End
  End

  Describe "scale_in_redis_cluster_shard()"
    It "keeps the existing Redis 6 forget and repair path during scale-in"
      CURRENT_SHARD_COMPONENT_SHORT_NAME=shard-a
      KB_CLUSTER_POD_FQDN_LIST=r-shard-a-0.svc,r-shard-b-0.svc
      KB_CLUSTER_COMPONENT_LIST=shard-a,shard-b SERVICE_PORT=6379
      forget_fail_node_when_cluster_is_ok() { echo "forget $*"; }
      check_slots_covered() { return 1; }
      fix_cluster_slots() { echo "fix $*"; }
      When call scale_in_redis_cluster_shard
      The status should eq 1
      The output should include "forget 127.0.0.1 6379"
      The output should include "fix r-shard-b-0.svc:6379 6379"
      The stderr should include "defer current lifecycle action"
    End
  End
End
