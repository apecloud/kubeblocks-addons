# shellcheck shell=bash

Describe "MinIO ComponentDefinition compatibility"
  chart_path() {
    printf '%s' "${MINIO_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/minio}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  check_rendered_definition() {
    expected_registry=$1
    shift
    # Match the literal port expansion in the rendered roleProbe.
    # shellcheck disable=SC2016
    helm template minio "$(chart_path)" "$@" | ruby -ryaml -e '
      docs = YAML.load_stream(STDIN.read).compact
      definitions = docs.select { |doc| doc["kind"] == "ComponentDefinition" }
      abort "expected one ComponentDefinition" unless definitions.length == 1
      definition = definitions.first
      name = definition.fetch("metadata").fetch("name")
      old_names = %w[minio-1.2.0-alpha.0 minio-1.2.0-alpha.1]
      abort "must not overwrite immutable fields on #{name}" if old_names.include?(name)
      abort "definition must be retained" unless definition.dig("metadata", "annotations", "helm.sh/resource-policy") == "keep"
      abort "enableServiceLinks must be boolean false" unless definition.dig("spec", "runtime", "enableServiceLinks") == false
      abort "memberJoin must share minio mounts" unless definition.dig("spec", "lifecycleActions", "memberJoin", "exec", "container") == "minio"
      init_container = definition.dig("spec", "runtime", "initContainers").find { |c| c["name"] == "init" }
      pod_name = init_container.fetch("env", []).find { |var| var["name"] == "MINIO_POD_NAME" }
      abort "init must use the Pod name" unless pod_name&.dig("valueFrom", "fieldRef", "fieldPath") == "metadata.name"
      command = definition.dig("spec", "lifecycleActions", "roleProbe", "exec", "command")
      abort "roleProbe must use the MinIO API port" unless command.any? { |arg| arg.include?("127.0.0.1:${MINIO_API_PORT:-9000}") }

      accounts = definition.fetch("spec").fetch("systemAccounts")
      expected = [{"name" => "root", "initAccount" => true, "passwordConfig" => {
        "length" => 16, "numDigits" => 8, "letterCase" => "MixedCases"
      }}]
      abort "root password generation policy changed or uses deprecated field" unless accounts == expected

      version = docs.find { |doc| doc["kind"] == "ComponentVersion" && doc.dig("metadata", "name") == "minio" }
      rules = version.fetch("spec").fetch("compatibilityRules")
      releases = version.fetch("spec").fetch("releases")
      versions = releases.map { |release| release.fetch("serviceVersion") }.sort
      abort "unexpected service versions: #{versions}" unless versions == %w[2024.6.29 2025.10.15]
      expected_init = "#{ARGV.fetch(0)}/apecloud/kubectl:1.29"
      releases.each do |release|
        init = release.dig("images", "init")
        abort "expected #{expected_init} for #{release.fetch("name")}, got #{init}" unless init == expected_init
        patterns = rules.select { |rule| rule.fetch("releases").include?(release.fetch("name")) }
                        .flat_map { |rule| rule.fetch("compDefs") }
        [*old_names, name].each do |definition_name|
          abort "release #{release.fetch("name")} excludes #{definition_name}" unless patterns.any? { |pattern| Regexp.new(pattern).match?(definition_name) }
        end
      end
    ' "$expected_registry"
  }

  check_supported_kubeblocks_versions() (
    contract_dir=$(mktemp -d) || return
    trap 'rm -rf "$contract_dir"' EXIT
    mkdir "$contract_dir/templates" || return
    cat > "$contract_dir/Chart.yaml" <<'YAML'
apiVersion: v2
name: minio-compatibility-test
version: 0.1.0
YAML
    cat > "$contract_dir/templates/versions.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: minio-compatibility-test
data:
  {{- range $version := list "1.0.0" "1.0.2" "1.1.0" "1.1.9" "1.2.0" "1.2.1" "1.3.0" }}
  {{ $version | quote }}: {{ semverCompare $.Values.supported $version | quote }}
  {{- end }}
YAML
    supported=$(ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("annotations").fetch("addon.kubeblocks.io/kubeblocks-version")' "$(chart_path)/Chart.yaml") || return
    helm template minio-compatibility-test "$contract_dir" --set-string "supported=$supported" | ruby -ryaml -e '
      versions = YAML.load_stream(STDIN.read).compact.first.fetch("data")
      # Check stable releases here. The addon controller normalizes constraints
      # for prerelease runtimes; raw semverCompare does not model that behavior.
      versions.each do |version, accepted|
        expected = %w[1.0.0 1.0.2 1.1.0 1.1.9].include?(version) ? "false" : "true"
        abort "unexpected compatibility for #{version}: #{accepted}" unless accepted == expected
      end
    '
  )

  It "installs a retained definition that preserves the root password policy and disables service links"
    When call check_rendered_definition docker.io
    The status should be success
  End

  It "keeps old and new definitions compatible during addon upgrades"
    When call check_rendered_definition docker.io --is-upgrade
    The status should be success
  End

  It "uses the configured registry for the kubectl init image in both releases"
    When call check_rendered_definition registry.example.com --set image.registry=registry.example.com
    The status should be success
  End

  It "limits supported stable KubeBlocks versions to 1.2 or later"
    When call check_supported_kubeblocks_versions
    The status should be success
  End
End
