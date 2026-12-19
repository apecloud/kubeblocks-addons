# shellcheck shell=sh

Describe "Kafka KubeBlocks API contract"
  chart_path() {
    printf '%s' "${KAFKA_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/kafka}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  check_api_contract() {
    rendered=$(helm template kafka "$(chart_path)" "$@") || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      docs = YAML.load_stream(STDIN.read).compact
      version = YAML.safe_load(File.read(ARGV.fetch(0))).fetch("version")
      components = %w[kafka-combine kafka-broker kafka-controller kafka-exporter]
      expected = {
        "ComponentDefinition" => (components + ["kafka27-broker"]).map { |name| "#{name}-#{version}" },
        "ComponentVersion" => components,
        "ClusterDefinition" => ["kafka"]
      }

      docs.each do |doc|
        annotations = doc.dig("metadata", "annotations") || {}
        name = doc.dig("metadata", "name")
        raise "#{name}: unexpected skip-immutable-check" if annotations.key?("apps.kubeblocks.io/skip-immutable-check")
        next unless expected.key?(doc["kind"])
        unless annotations["kubeblocks.io/crd-api-version"] == "apps.kubeblocks.io/v1"
          raise "#{name}: missing or incorrect crd-api-version"
        end
      end

      expected.each do |kind, names|
        objects = docs.select { |doc| doc["kind"] == kind }
        actual = objects.map { |doc| doc.dig("metadata", "name") }
        raise "unexpected #{kind} names: #{actual.inspect}" unless actual.sort == names.sort
      end
    ' "$(chart_path)/Chart.yaml" || return

    printf '%s\n' "$rendered" | grep -Fc 'apps.kubeblocks.io/skip-immutable-check' || [ "$?" -eq 1 ]
  }

  It "preserves API annotations and omits skip-immutable-check on install"
    When call check_api_contract
    The status should be success
    The output should equal "0"
  End

  It "preserves API annotations and omits skip-immutable-check on upgrade"
    When call check_api_contract --is-upgrade
    The status should be success
    The output should equal "0"
  End
End
