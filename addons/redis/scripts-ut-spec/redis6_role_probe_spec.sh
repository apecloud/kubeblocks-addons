# shellcheck shell=bash
# shellcheck disable=SC2034

source ./utils.sh
common_library_file="./common.sh"
generate_common_library "$common_library_file"

Describe "Redis 6 role probe"
  Include ../scripts/redis6-role-probe.sh
  Include $common_library_file
  cleanup() { rm -f "$common_library_file"; }
  AfterAll 'cleanup'

  setup_probe() {
    CURRENT_POD_NAME="redis-0"
    CURRENT_POD_IP="10.0.0.1"
    REDIS_POD_NAME_LIST="redis-1,redis-0"
    SENTINEL_COMPONENT_NAME="sentinel"
    SENTINEL_POD_FQDN_LIST="s1,s2,s3"
    SERVICE_PORT=6380
    REDIS_COMPONENT_NAME="redis"
    REDIS_CLI_TLS_CMD="--tls --cacert /tls/ca.crt"
    REDIS_DEFAULT_PASSWORD='redis test password'
    SENTINEL_PASSWORD='sentinel test password'
  }
  Before 'setup_probe'

  timeout() {
    [[ "$1 $2 $3 $4 $5 $6" == "1 redis-cli --tls --cacert /tls/ca.crt --raw" ]] || return 1
    shift 6
    if [[ "$*" == "-p 6380 ROLE" && "$REDISCLI_AUTH" == "$REDIS_DEFAULT_PASSWORD" ]]; then
      echo "$local_role"
      return
    fi
    [[ "$REDISCLI_AUTH" == "$SENTINEL_PASSWORD" && "$*" == "-h "*" -p 26379 SENTINEL get-master-addr-by-name redis" ]] || return 1
    local answer
    case "$2" in
      s1) answer=$first ;;
      s2) answer=$second ;;
      s3) answer=$third ;;
    esac
    case "$answer" in
      self) printf '%s\n%s\n' "$CURRENT_POD_IP" "$SERVICE_PORT" ;;
      other) printf '10.0.0.10\n6380\n' ;;
      wrong_port) printf '%s\n6379\n' "$CURRENT_POD_IP" ;;
      empty) return 0 ;;
      down) return 124 ;;
    esac
  }

  Context "local ROLE and votes from the configured Sentinels"
    Parameters
      master self down self primary
      master self self other primary
      master other other self secondary
      master wrong_port self wrong_port secondary
      slave self self self secondary
      master self empty empty primary
      master self empty other secondary
      master self empty down primary
      master empty empty empty primary
      master empty empty down primary
      master down down down primary
    End
    It "reports $5 for local $1 and Sentinel replies $2/$3/$4"
      local_role=$1 first=$2 second=$3 third=$4
      When call probe_redis_60_role
      The status should be success
      The stdout should eq "$5"
    End
  End

  It "does not bootstrap a different pod when Sentinel has no registration"
    CURRENT_POD_NAME="redis-1"
    local_role=master first=empty second=empty third=empty
    When call probe_redis_60_role
    The stdout should eq secondary
  End

  Context "existing dbctl modes"
    run_probe() (
      exec() { echo "$*"; exit 0; }
      export -f exec
      export SERVICE_VERSION SENTINEL_COMPONENT_NAME FIXED_POD_IP_ENABLED REDIS_ADVERTISED_PORT REDIS_LB_ADVERTISED_PORT REDIS_HOST_NETWORK_PORT
      bash ../scripts/redis6-role-probe.sh
    )
    Parameters
      "6.2.17" "" "" "" ""
      "6.0.20" true "" "" ""
      "6.0.20" "" nodeports "" ""
      "6.0.20" "" "" lbports ""
      "6.0.20" "" "" "" 6380
    End
    It "executes dbctl for version=$1 fixed=$2 advertised=$3$4$5"
      SERVICE_VERSION=$1 FIXED_POD_IP_ENABLED=$2 REDIS_ADVERTISED_PORT=$3 REDIS_LB_ADVERTISED_PORT=$4 REDIS_HOST_NETWORK_PORT=$5
      When run run_probe
      The status should be success
      The stdout should eq "/tools/dbctl redis getrole"
    End
  End
End
