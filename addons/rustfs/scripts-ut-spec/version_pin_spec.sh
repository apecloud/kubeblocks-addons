# shellcheck shell=sh

Describe "RustFS version selection"
  repo_root() {
    printf "%s" "${SHELLSPEC_CWD:?}"
  }

  read_source_versions() {
    ruby -ryaml -e '
      root = ARGV.fetch(0)
      addon_chart = YAML.load_file(File.join(root, "addons/rustfs/Chart.yaml"))
      cluster_chart = YAML.load_file(File.join(root, "addons-cluster/rustfs/Chart.yaml"))
      values = YAML.load_file(File.join(root, "addons/rustfs/values.yaml"))
      releases = values.fetch("versions")
      expected = %w[1.1.0 1.0.7]
      abort "unexpected versions" unless releases.map { |r| r.fetch("version") } == expected
      releases.each do |r|
        abort "inconsistent version mapping" unless r["version"] == r["tag"] && r["version"] == r["serviceVersion"]
      end
      abort "expected only 1.1.0 as default" unless releases.first["isDefault"] == true && !releases.last["isDefault"]
      puts [
        addon_chart.fetch("version"),
        cluster_chart.fetch("version"),
        addon_chart.fetch("appVersion"),
        cluster_chart.fetch("appVersion")
      ].join("|")
    ' "$(repo_root)"
  }

  prepare_chart() {
    tmp_dir=$(mktemp -d -t rustfs-version-pin-XXXXXX) || return $?
    mkdir -p "${tmp_dir}/addons" "${tmp_dir}/addons-cluster" || return $?
    cp -R "$(repo_root)/addons/rustfs" "${tmp_dir}/addons/rustfs" || return $?
    cp -R "$(repo_root)/addons/kblib" "${tmp_dir}/addons/kblib" || return $?
    cp -R "$(repo_root)/addons-cluster/rustfs" "${tmp_dir}/addons-cluster/rustfs" || return $?
    cp -R "$(repo_root)/addons-cluster/kblib" "${tmp_dir}/addons-cluster/kblib" || return $?
    helm dependency build "${tmp_dir}/addons/rustfs" >/dev/null || return $?
    helm dependency build "${tmp_dir}/addons-cluster/rustfs" >/dev/null || return $?
  }

  cleanup_chart() {
    chart_dir=${tmp_dir:-}
    tmp_dir=
    [ -n "${chart_dir}" ] || return 0
    "${cleanup_rm:-rm}" -rf "${chart_dir}" || return $?
    [ ! -e "${chart_dir}" ]
  }

  render_component_version() {
    helm template test "${tmp_dir}/addons/rustfs" \
      --show-only templates/cmpv.yaml
  }

  validate_rendered_release() {
    render_component_version | ruby -ryaml -e '
      document = YAML.load_stream($stdin.read).find { |item| item.is_a?(Hash) && item["kind"] == "ComponentVersion" }
      abort "ComponentVersion is missing" unless document
      releases = document.dig("spec", "releases")
      expected = %w[1.1.0 1.0.7]
      abort "unexpected compatible releases" unless document.dig("spec", "compatibilityRules", 0, "releases") == expected
      abort "unexpected release names" unless releases.map { |r| r.fetch("name") } == expected
      releases.zip(expected).each do |release, version|
        image = "docker.io/rustfs/rustfs:#{version}"
        images = release.fetch("images")
        actual = [release.fetch("serviceVersion"), images["rustfs"], images["roleProbe"], images["init"]]
        abort "unexpected rendered release: #{actual.join("|")}" unless actual == [version, image, image, "docker.io/apecloud/kubeblocks-tools:1.0.0"]
      end
      puts expected.join("|")
    '
  }

  delete_role_probe_image() {
    ruby -e '
      path = ARGV.fetch(0)
      source = File.read(path)
      abort "roleProbe image line is missing" unless source.sub!(/^\s+roleProbe:.*\n/, "")
      File.write(path, source)
    ' "${tmp_dir}/addons/rustfs/templates/cmpv.yaml"
  }

  replace_role_probe_with_wrong_version() {
    ruby -e '
      path = ARGV.fetch(0)
      source = File.read(path)
      replacement = "        roleProbe: docker.io/rustfs/rustfs:1.0.7\n"
      abort "roleProbe image line is missing" unless source.sub!(/^\s+roleProbe:.*\n/, replacement)
      File.write(path, source)
    ' "${tmp_dir}/addons/rustfs/templates/cmpv.yaml"
  }

  validate_without_role_probe_image() {
    delete_role_probe_image || return $?
    validate_rendered_release
  }

  validate_with_wrong_role_probe_image() {
    replace_role_probe_with_wrong_version || return $?
    validate_rendered_release
  }

  validate_readme_boundaries() {
    addon_render=$(helm template test "${tmp_dir}/addons/rustfs") || return $?
    cluster_render=$(helm template test "${tmp_dir}/addons-cluster/rustfs") || return $?
    printf '%s\n---\n%s\n' "${addon_render}" "${cluster_render}" | ruby -ryaml -e '
      readme = File.read(ARGV.fetch(0))
      documents = YAML.load_stream($stdin.read).select { |item| item.is_a?(Hash) }
      component_definition = documents.find { |item| item["kind"] == "ComponentDefinition" }
      component_version = documents.find { |item| item["kind"] == "ComponentVersion" }
      cluster = documents.find { |item| item["kind"] == "Cluster" }
      abort "rendered source objects are missing" unless component_definition && component_version && cluster

      release = component_version.dig("spec", "releases").fetch(0)
      images = release.fetch("images")
      component = cluster.dig("spec", "componentSpecs").fetch(0)
      replica_limit = component_definition.dig("spec", "replicasLimit")
      member_leave = component_definition.dig("spec", "lifecycleActions", "memberLeave", "exec", "command").join("\n")
      abort "unexpected default" unless component["serviceVersion"] == "1.1.0" && component_definition.dig("spec", "serviceVersion") == "1.1.0"
      version_var = component_definition.dig("spec", "vars").find { |v| v["name"] == "SERVICE_VERSION" }
      abort "missing runtime service version" unless version_var && version_var.dig("valueFrom", "componentVarRef", "serviceVersion") == "Required"

      required = [
        release.fetch("serviceVersion"),
        images.fetch("rustfs"),
        images.fetch("init"),
        "creates #{component.fetch("replicas")} replicas",
        "docker.io/rustfs/rustfs:1.0.7",
        "--set version=1.0.7",
        "Scale-in is rejected",
        "#{replica_limit.fetch("minReplicas")} through #{replica_limit.fetch("maxReplicas")} replicas",
        "`minReplicas: #{replica_limit.fetch("minReplicas")}`"
      ]
      missing = required.reject { |text| readme.include?(text) }
      abort "README boundary facts are missing: #{missing.join(" | ")}" unless missing.empty?
      abort "memberLeave no longer rejects scale-in" unless member_leave.include?("does not support scale-in") && member_leave.match?(/exit\s+1/)
      puts "README matches rendered version, replica, and scale-in boundaries"
    ' "$(repo_root)/addons/rustfs/README.md"
  }

  validate_cleanup_rejects_false_success() {
    chart_dir=${tmp_dir:?}
    fake_rm="${chart_dir}/fake-rm"
    printf '%s\n' '#!/bin/sh' 'exit 0' >"${fake_rm}" || return $?
    chmod +x "${fake_rm}" || return $?

    cleanup_rm=${fake_rm}
    cleanup_chart
    cleanup_status=$?
    cleanup_rm=
    tmp_dir=${chart_dir}

    [ "${cleanup_status}" -ne 0 ] || return 1
    [ -d "${chart_dir}" ] || return 1

    command rm -rf "${chart_dir}" || return $?
    [ ! -e "${chart_dir}" ] || return 1
    tmp_dir=
    printf '%s\n' "cleanup false-success rejected; trusted teardown removed one root"
  }

  BeforeEach 'prepare_chart'
  AfterEach 'cleanup_chart'

  It "keeps chart versions and defaults both charts to 1.1.0"
    When call read_source_versions
    The status should be success
    The output should eq "0.1.2|0.1.1|1.1.0|1.1.0"
  End

  It "maps both releases to their runtime, roleProbe and init images"
    When call validate_rendered_release
    The status should be success
    The output should eq "1.1.0|1.0.7"
  End

  It "rejects a release without the roleProbe image mapping"
    When call validate_without_role_probe_image
    The status should be failure
    The stderr should include "unexpected rendered release"
  End

  It "rejects a roleProbe image pinned to another release"
    When call validate_with_wrong_role_probe_image
    The status should be failure
    The stderr should include "unexpected rendered release"
  End

  It "keeps the README aligned with rendered version and scaling boundaries"
    When call validate_readme_boundaries
    The status should be success
    The output should eq "README matches rendered version, replica, and scale-in boundaries"
  End

  It "rejects cleanup success while the chart tree still exists"
    When call validate_cleanup_rejects_false_success
    The status should be success
    The output should eq "cleanup false-success rejected; trusted teardown removed one root"
  End
End
