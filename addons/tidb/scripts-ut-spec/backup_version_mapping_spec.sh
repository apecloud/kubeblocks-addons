# shellcheck shell=sh

Describe "TiDB backup image version mappings"
  chart_path() {
    printf '%s' "${TIDB_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/tidb}"
  }

  build_dependencies() {
    helm dependency build "$(chart_path)" >/dev/null
  }
  BeforeAll 'build_dependencies'

  image_tags() {
    rendered=$(helm template tidb "$(chart_path)" --show-only templates/backuppolicytemplate.yaml) || return
    printf '%s\n' "$rendered" | ruby -ryaml -e '
      methods = YAML.safe_load(STDIN.read).fetch("spec").fetch("backupMethods")
      method = methods.find { |m| m.fetch("name") == ARGV.fetch(0) }
      env = method.fetch("env").find { |e| e.fetch("name") == "IMAGE_TAG" }
      mapping = env.fetch("valueFrom").fetch("versionMapping")
      %w[6 7 8].each do |major|
        matches = mapping.select { |entry| entry.fetch("serviceVersions").include?(major) }
        abort "expected one #{method.fetch("name")} IMAGE_TAG for #{major}" unless matches.size == 1
        puts "#{major}=#{matches.first.fetch("mappedValue")}"
      end
    ' "$1"
  }

  Parameters
    br
    br-log
  End

  It "maps TiDB 6, 7 and 8 to their BR images for $1"
    When call image_tags "$1"
    The status should be success
    The output should equal "6=v6.5.12
7=v7.5.2
8=v8.4.0"
  End
End
