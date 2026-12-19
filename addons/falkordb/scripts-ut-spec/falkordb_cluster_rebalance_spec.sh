# shellcheck shell=bash

Describe "FalkorDB cluster rebalance"
  script=../ops-scripts/falkordb-cluster-rebalance.sh

  setup() {
    CURRENT_POD_NAME=fdb-shard-a-0
    CURRENT_SHARD_COMPONENT_NAME=fdb-shard-a
    CLUSTER_NAMESPACE=test
    CLUSTER_DOMAIN=cluster.local
    host=fdb-shard-a-0.fdb-shard-a-headless.test.svc.cluster.local
    unset SERVICE_PORT CLUSTER_DATA_OPERATION_TIMEOUT REDIS_CLI_TLS_CMD
    unset REDIS_DEFAULT_PASSWORD REDISCLI_AUTH
    redis_rc=0
    auth_file="$SHELLSPEC_TMPBASE/rebalance.auth"
    : > "$auth_file"
  }
  BeforeEach setup

  timeout() {
    echo "TIMEOUT=$*"
    shift
    "$@"
  }

  redis-cli() {
    echo "ARGV=$*"
    printf 'FIRST=<%s> SECOND=<%s>\n' "$1" "$2"
    # Keep the mock's view of the credential separate from script logs and argv.
    echo "AUTH=${REDISCLI_AUTH-<unset>}" > "$auth_file"
    return "$redis_rc"
  }

  It "clears inherited auth and uses the default endpoint and timeout without TLS"
    REDISCLI_AUTH=stale
    When run source "$script"
    The status should be success
    The contents of file "$auth_file" should equal 'AUTH=<unset>'
    The output should include "TIMEOUT=1800 redis-cli --cluster rebalance $host:6379 --cluster-use-empty-masters --cluster-yes"
    The output should include "ARGV=--cluster rebalance $host:6379 --cluster-use-empty-masters --cluster-yes"
    The output should include 'auth=disabled'
    The output should include 'tls=disabled'
    The output should not include '--tls'
    The output should not include ' -a'
  End

  It "passes the password only through the command environment"
    REDIS_DEFAULT_PASSWORD=s3cr3t
    When run source "$script"
    The status should be success
    The contents of file "$auth_file" should equal 'AUTH=s3cr3t'
    The output should include 'auth=enabled'
    The output should include 'TIMEOUT=1800 redis-cli'
    The output should include 'ARGV=--cluster rebalance'
    The output should not include 's3cr3t'
    The output should not include ' -a'
    The stderr should be blank
  End

  Context "when called in the same shell"
    Include "$script"

    It "leaves REDISCLI_AUTH unset after an authenticated rebalance"
      REDIS_DEFAULT_PASSWORD=s3cr3t
      When call do_rebalance "$host:6379" 60
      The status should be success
      The contents of file "$auth_file" should equal 'AUTH=s3cr3t'
      The variable REDISCLI_AUTH should be undefined
      The output should not include 's3cr3t'
    End
  End

  It "passes separate TLS flags, the host network port and the operation timeout"
    REDIS_CLI_TLS_CMD="--tls --insecure"
    SERVICE_PORT=7001
    CLUSTER_DATA_OPERATION_TIMEOUT=60
    When run source "$script"
    The status should be success
    The output should include 'tls=enabled'
    The output should include 'TIMEOUT=60 redis-cli'
    The output should include 'FIRST=<--tls> SECOND=<--insecure>'
    The output should include "ARGV=--tls --insecure --cluster rebalance $host:7001 --cluster-use-empty-masters --cluster-yes"
  End

  Context "with an invalid port or timeout"
    Parameters
      SERVICE_PORT abc
      SERVICE_PORT 0
      SERVICE_PORT 70000
      CLUSTER_DATA_OPERATION_TIMEOUT 0
      CLUSTER_DATA_OPERATION_TIMEOUT -1
      CLUSTER_DATA_OPERATION_TIMEOUT x
    End
    It "rejects $1=$2 before connecting"
      printf -v "$1" '%s' "$2"
      When run source "$script"
      The status should equal 1
      The stderr should include "$1"
      The output should not include 'ARGV='
    End
  End

  Context "with a missing endpoint variable"
    Parameters
      CURRENT_POD_NAME
      CURRENT_SHARD_COMPONENT_NAME
      CLUSTER_NAMESPACE
      CLUSTER_DOMAIN
    End
    It "rejects an empty $1 before connecting"
      printf -v "$1" '%s' ''
      When run source "$script"
      The status should equal 1
      The stderr should equal "Error: Required environment variable $1 is not set."
      The output should not include 'ARGV='
    End
  End

  without_timeout() {
    unset -f timeout
    local PATH=/nonexistent
    source "$script"
  }

  It "refuses to connect if the timeout command is missing"
    When run without_timeout
    The status should equal 1
    The stderr should include 'timeout'
    The output should not include 'ARGV='
  End

  It "propagates redis-cli failure"
    redis_rc=1
    When run source "$script"
    The status should equal 1
    The output should include 'ARGV=--cluster rebalance'
  End

  It "propagates exit code 124 and reports the timeout"
    redis_rc=124
    When run source "$script"
    The status should equal 124
    The output should include 'ARGV=--cluster rebalance'
    The stderr should include 'timeout'
  End
End

Describe "FalkorDB rebalance and restore images"
  # release-1.1 CI does not prebuild chart dependencies, so build kblib offline in a scratch copy.
  prepare_chart() {
    chart_root="$SHELLSPEC_TMPBASE/rebalance-chart"
    mkdir -p "$chart_root/addons"
    cp -R "${SHELLSPEC_PROJECT_ROOT:?}/addons/falkordb" "${SHELLSPEC_PROJECT_ROOT:?}/addons/kblib" "$chart_root/addons/"
    helm dependency build --skip-refresh "$chart_root/addons/falkordb" >/dev/null
  }
  BeforeAll prepare_chart

  render_template() {
    helm template test "$chart_root/addons/falkordb" \
      --set image.registry=registry.example.com \
      --set image.repository=team/falkordb \
      --show-only "templates/$1"
  }

  It "runs one inline rebalance Job with the matching service version image"
    When call render_template opsdefinition-rebalance.yaml
    The status should be success
    The output should satisfy ruby -ryaml -e '
      spec = YAML.load(STDIN.read).fetch("spec")
      mappings = spec.fetch("componentInfos").first.fetch("imageMappings")
      %w[4.12.5 4.14.12].each do |version|
        image = "registry.example.com/team/falkordb:v#{version}"
        expected = {"serviceVersions" => [version], "images" => {"falkordb-rebalance" => image}}
        abort "missing mapping for #{version}" unless mappings.include?(expected)
      end
      job = spec.fetch("actions").first.fetch("workload")
      abort "expected a Job without retries" unless job["type"] == "Job" && job["backoffLimit"] == 0
      pod = job.fetch("podSpec")
      abort "unexpected restart policy" unless pod["restartPolicy"] == "Never"
      containers = pod.fetch("containers")
      abort "unexpected containers" unless containers.map { |c| c["name"] } == ["falkordb-rebalance"]
      container = containers.first
      abort "wrong fallback" unless container["image"] == "registry.example.com/team/falkordb:v4.12.5"
      script = File.read("../ops-scripts/falkordb-cluster-rebalance.sh")
      abort "missing inline script" unless container.fetch("command").map(&:chomp) == ["bash", "-c", script.chomp]
    '
    The output should not include 'busybox'
    The output should not include 'ape-dts'
    The output should not include 'REDIS_URL'
    The output should not include 'REDIS_DEFAULT_USER'
    The output should not include 'initContainers'
    The output should not include 'volumes:'
    The output should not include 'volumeMounts:'
  End

  It "retains the restore image in backupactionset.yaml"
    When call render_template backupactionset.yaml
    The status should be success
    The output should include 'image: registry.example.com/apecloud/ape-dts:2.0.26-alpha.16'
  End
End
