# shellcheck shell=bash

Describe "MinIO ComponentDefinition compatibility"
  chart_path() {
    printf '%s' "${MINIO_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/minio}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" --skip-refresh >/dev/null
  }
  BeforeAll 'build_dependencies'

  check_rendered_definition() {
    helm template minio "$(chart_path)" "$@" | ruby -ryaml -e '
      docs = YAML.load_stream(STDIN.read).compact
      definitions = docs.select { |doc| doc["kind"] == "ComponentDefinition" }
      abort "expected one ComponentDefinition" unless definitions.length == 1
      definition = definitions.first
      name = definition.fetch("metadata").fetch("name")
      old_name = "minio-1.1.0-alpha.0"
      abort "must not overwrite immutable fields on #{name}" if name == old_name
      abort "definition must be retained" unless definition.dig("metadata", "annotations", "helm.sh/resource-policy") == "keep"
      abort "enableServiceLinks must be boolean false" unless definition.dig("spec", "runtime", "enableServiceLinks") == false

      version = docs.find { |doc| doc["kind"] == "ComponentVersion" && doc.dig("metadata", "name") == "minio" }
      abort "missing ComponentVersion/minio" unless version
      rules = version.fetch("spec").fetch("compatibilityRules")
      releases = version.fetch("spec").fetch("releases")
      abort "expected at least one MinIO release" if releases.empty?
      releases.each do |release|
        release_name = release.fetch("name")
        patterns = rules.select { |rule| rule.fetch("releases").include?(release_name) }
                        .flat_map { |rule| rule.fetch("compDefs") }
        [old_name, name].each do |definition_name|
          unless patterns.any? { |pattern| Regexp.new(pattern).match?(definition_name) }
            abort "release #{release_name} excludes #{definition_name}"
          end
        end
      end
    '
  }

  It "installs a retained definition with service links disabled"
    When call check_rendered_definition
    The status should be success
  End

  It "keeps old and new definitions compatible during addon upgrades"
    When call check_rendered_definition --is-upgrade
    The status should be success
  End
End
