# shellcheck shell=bash
# shellcheck disable=SC2016

Describe "NebulaGraph ParametersDefinition selectors"
  validate_parameter_definitions() {
    helm template kb-addon-nebula .. | ruby -ryaml -e '
      rendered = $stdin.read
      definitions = YAML.load_stream(rendered).compact.select { |d| d["kind"] == "ParametersDefinition" }
      roles = %w[graphd metad storaged]
      roles.each do |role|
        name = "nebula-#{role}"
        pd = definitions.find { |d| d.dig("metadata", "name") == "#{name}-pd" }
        abort "missing #{name}-pd" unless pd
        spec = pd.fetch("spec")
        selector = spec.fetch("componentDef")
        abort "#{name}: wrong selector #{selector}" unless selector == "^#{name}-"
        abort "#{name}: unquoted selector" unless rendered.include?(%Q{  componentDef: "#{selector}"\n})

        pattern = Regexp.new(selector)
        %w[1.2.0-alpha.0 1.2.0-alpha.1 1.2.0 1.3.0].each do |version|
          abort "#{name}: missed #{version}" unless pattern.match?("#{name}-#{version}")
        end
        others = (roles - [role]).map { |other| "nebula-#{other}-1.2.0" }
        (others + ["mysql-1.2.0", "other-#{name}-1.2.0", "#{name}x-1.2.0"]).each do |other|
          abort "#{name}: matched #{other}" if pattern.match?(other)
        end

        scope = YAML.load_file("../configs/#{name}-effect-scope.yaml")
        expected = {
          "templateName" => "#{name}-config",
          "fileName" => "#{name}.conf",
          "fileFormatConfig" => {"format" => "props-ultra"},
          "staticParameters" => scope.fetch("staticParameters"),
          "dynamicParameters" => scope.fetch("dynamicParameters")
        }
        expected.each { |key, value| abort "#{name}: changed #{key}" unless spec.fetch(key) == value }
        schema = spec.fetch("parametersSchema")
        abort "#{name}: changed topLevelKey" unless schema.fetch("topLevelKey") == "Nebula#{role.capitalize}Parameter"
        abort "#{name}: changed CUE" unless schema.fetch("cue").strip == File.read("../configs/#{name}-constraint.cue").strip
      end
    '
  }

  It "matches only versions of the corresponding component and preserves its parameter template"
    When call validate_parameter_definitions
    The status should be success
  End
End
