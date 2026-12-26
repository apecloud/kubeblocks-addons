# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0

Describe "OceanBase CE datafile sizing"
  chart_path() {
    printf '%s' "${SHELLSPEC_CWD:?}/addons/oceanbase-ce"
  }

  cluster_chart_path() {
    printf '%s' "${SHELLSPEC_CWD:?}/addons-cluster/oceanbase-ce"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null &&
      helm dependency build "$(cluster_chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  check_sizes() (
    tmpdir=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmpdir"' EXIT
    mkdir "$tmpdir/templates" || exit 1
    printf 'apiVersion: v2\nname: sizing\nversion: 0.1.0\n' > "$tmpdir/Chart.yaml"
    ruby -ryaml - "$(chart_path)" "$tmpdir" <<'RUBY'
chart, fixture = ARGV
sizes = {
  "512Mi" => 1, "1Gi" => 1, "5Gi" => 1, "6Gi" => 1, "7Gi" => 2,
  "10Gi" => 5, "12Gi" => 7, "20Gi" => 14, "25600Mi" => 19, "30Gi" => 23,
  "40Gi" => 32, "50Gi" => 42, "60Gi" => 51, "63Gi" => 53, "80Gi" => 68,
  "90Gi" => 77, "100Gi" => 85, "110Gi" => 94
}
legacy = {"20Gi" => 17, "30Gi" => 26, "50Gi" => 43, "90Gi" => 77, "110Gi" => 94}
logs = {"20Gi" => 17, "40Gi" => 34, "50Gi" => 43}

def bytes(size)
  size.to_i * (size.end_with?("Mi") ? 2**20 : 2**30)
end

# Replace only the KubeBlocks lookups. Helm evaluates all sizing expressions.
expected = {}
File.open("#{fixture}/templates/sizes.yaml", "w") do |out|
  out.puts "apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: sizes\ndata:"
  {"oceanbase-config" => sizes, "oceanbase-config-legacy" => legacy}.each do |name, cases|
    template = File.read("#{chart}/config/#{name}.tpl")
      .gsub('getContainerMemory ( index $.podSpec.containers 0 )', (8 * 2**30).to_s)
      .gsub('getContainerCPU ( index $.podSpec.containers 0 )', "4")
    cases.each_with_index do |(data, size), i|
      log = logs.keys[i % logs.size]
      key = "#{name}-data-#{data}-log-#{log}"
      expected[key] = {"datafile_size" => "#{size}G", "log_disk_size" => "#{logs.fetch(log)}G"}
      config = template.gsub('getComponentPVCSizeByName $.component "data-file"', bytes(data).to_s)
                       .gsub('getComponentPVCSizeByName $.component "data-log"', bytes(log).to_s)
      out.puts "  #{key}: |-", config.gsub(/^/, "    ")
    end
  end
end
rendered = IO.popen(["helm", "template", "sizing", fixture], &:read)
abort "sizing fixture failed" unless $?.success?
configs = YAML.load(rendered).fetch("data")
expected.each do |key, params|
  lines = configs.fetch(key).lines(chomp: true)
  params.each do |param, value|
    abort "#{key}: expected #{param}=#{value}, got #{lines.inspect}" unless lines.include?("#{param}=#{value}")
  end
end
RUBY
  )

  check_config_maps() {
    local rendered
    rendered=$(helm template sizing "$(chart_path)" "$@") || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      chart, keep = ARGV
      version = YAML.load_file("#{chart}/Chart.yaml").fetch("version")
      docs = YAML.load_stream(STDIN.read).compact
      name = "oceanbase-ce-#{version}"
      definition = docs.find { |d| d["kind"] == "ComponentDefinition" && d.dig("metadata", "name") == name }
      # KubeBlocks selects the lexicographically greatest matching definition.
      abort "expected a newer #{name}" unless definition && name > "oceanbase-ce-1.1.0-alpha.0"
      config = definition.dig("spec", "configs").find { |c| c["name"] == "oceanbase-config" }
      current = "oceanbase-ce-config-#{version}"
      abort "expected template #{current}" unless config.fetch("template") == current
      {current => "oceanbase-config.tpl", "oceanbase-ce-config" => "oceanbase-config-legacy.tpl"}.each do |cm, file|
        doc = docs.find { |d| d["kind"] == "ConfigMap" && d.dig("metadata", "name") == cm }
        abort "wrong template for #{cm}" unless doc && doc.dig("data", "oceanbase.conf") == File.read("#{chart}/config/#{file}")
        metadata = doc.fetch("metadata")
        if keep == "default"
          abort "expected only keep on #{cm}" unless metadata["annotations"] == {"helm.sh/resource-policy" => "keep"}
        else
          abort "unexpected annotations on #{cm}" if metadata.key?("annotations")
        end
      end
    ' "$(chart_path)" "${1:-default}"
  }

  check_parameters() {
    local rendered
    rendered=$(helm template sizing "$(chart_path)") || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      version = YAML.load_file("#{ARGV.fetch(0)}/Chart.yaml").fetch("version")
      name = "oceanbase-ce-pcr-#{version}"
      docs = YAML.load_stream(STDIN.read).compact
      renderer = docs.find { |d| d["kind"] == "ParamConfigRenderer" && d.dig("metadata", "name") == name }
      abort "missing #{name}" unless renderer
      abort "wrong componentDef on #{name}" unless renderer.dig("spec", "componentDef") == "oceanbase-ce-#{version}"
      definitions = renderer.dig("spec", "parametersDefs")
      %w[oceanbase-ce-parameters-cc oceanbase-ce-sysvars-cc].each do |definition|
        abort "missing #{definition} on #{name}" unless definitions.include?(definition)
      end
      metadata = renderer.fetch("metadata")
      abort "expected keep on #{name}" unless metadata.dig("annotations", "helm.sh/resource-policy") == "keep"
    ' "$(chart_path)"
  }

  check_cluster() {
    local definition=$1 version=$2 rendered
    shift 2
    rendered=$(helm template obcluster "$(cluster_chart_path)" "$@") || return
    printf '%s\n' "$rendered" | ruby -ryaml -rrubygems -e '
      chart, definition, version = ARGV
      spec = YAML.load(STDIN.read).fetch("spec")
      component = spec.fetch("componentSpecs").first
      abort "unexpected cluster definition" unless spec["clusterDef"] == "oceanbase-ce"
      abort "unexpected topology" unless spec["topology"] == "distribution"
      abort "unexpected service version" unless component["serviceVersion"] == version
      if definition.empty?
        version = YAML.load_file("#{chart}/Chart.yaml").fetch("version")
        abort "expected a newer cluster chart" unless Gem::Version.new(version) > Gem::Version.new("1.1.0-alpha.0")
        abort "unexpected componentDef" if component.key?("componentDef")
      else
        abort "wrong componentDef" unless component["componentDef"] == definition
        abort "expected two replicas" unless component["replicas"] == 2
      end
    ' "$(cluster_chart_path)" "$definition" "$version"
  }

  package_contents() (
    tmpdir=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmpdir"' EXIT
    helm package "$(chart_path)" --destination "$tmpdir" >/dev/null || exit 1
    tar -tzf "$tmpdir"/oceanbase-ce-*.tgz
  )

  It "reserves space for slog and filesystem overhead without changing log or legacy sizes"
    When call check_sizes
    The status should be success
  End

  It "binds the new definition to the versioned template and retains both config maps"
    When call check_config_maps
    The status should be success
  End

  It "omits annotations on both config maps when retention is disabled"
    When call check_config_maps --set extra.keepResource=false
    The status should be success
  End

  It "retains the versioned parameter renderer and binds it to both parameter definitions"
    When call check_parameters
    The status should be success
  End

  It "bumps the cluster chart and leaves componentDef unset by default"
    When call check_cluster "" 4.3.0
    The status should be success
  End

  It "pins the original componentDef when scaling an existing cluster"
    When call check_cluster oceanbase-ce-1.1.0-alpha.0 4.4.2 \
      --set componentDef=oceanbase-ce-1.1.0-alpha.0 --set version=4.4.2 --set replicas=2
    The status should be success
  End

  It "excludes test directories from the chart archive"
    When call package_contents
    The status should be success
    The output should not include "oceanbase-ce/scripts-ut-spec/"
    The output should not include "oceanbase-ce/tests/"
  End
End
