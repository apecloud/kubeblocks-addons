# shellcheck shell=bash

Describe "MongoDB replica set dump image"
  dump_image_tag() {
    helm dependency build .. --skip-refresh >/dev/null || return
    helm template kb-addon-mongodb .. --show-only templates/backuppolicytemplate.yaml | ruby -ryaml -e '
      policy = YAML.load($stdin.read)
      dump = policy.dig("spec", "backupMethods").find { |method| method["name"] == "dump" }
      tag = dump.fetch("env").find { |env| env["name"] == "IMAGE_TAG" }
      mappings = tag.dig("valueFrom", "versionMapping")
      version = ARGV.fetch(0)
      match = mappings.find { |entry| entry.fetch("serviceVersions").include?(version) }
      match ||= mappings.find { |entry| version.start_with?(*entry.fetch("serviceVersions")) }
      puts match&.fetch("mappedValue")
    ' "$1"
  }

  It "uses a compatible shell and dump tools for MongoDB 4.0.28"
    When call dump_image_tag 4.0.28
    The status should be success
    The output should equal "4.4.29-multi"
  End
End
