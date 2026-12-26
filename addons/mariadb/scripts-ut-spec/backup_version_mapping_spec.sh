# shellcheck shell=sh
Describe "MariaDB physical backup and restore versions"
  manifest="${SHELLSPEC_TMPBASE:?}/mariadb-backup-versions.yaml"
  render_chart() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" > "$manifest" || return 1
  }
  BeforeAll render_chart

  check_versions() {
    awk '
      function fail(message) { print message; failed = 1 }
      /^---$/ { kind = name = root = ""; next }
      /^kind:/ { kind = $2 }
      /^[^ ]/ { root = $1; next }
      root == "metadata:" && /^  name:/ { name = $2 }
      root != "spec:" { next }
      /^  [^ ]/ { section = $1 }
      /^    [^ ]/ { item = $1; key = $3 }

      kind == "ActionSet" && name == "mariadb-physical-br" {
        if (section == "env:" && key == "IMAGE_TAG" && /^      value: "11\.4"$/) quoted++
        if (/^      image:/ && $2 ~ /:\$\(IMAGE_TAG\)$/) {
          if (section == "backup:" && item == "backupData:") backup++
          if (section == "restore:" && item == "prepareData:") restore++
        }
      }

      kind == "ComponentVersion" && name == "mariadb" && section == "releases:" {
        if (/^      serviceVersion:/) { releases[$2]++; count++ }
      }

      kind == "BackupPolicyTemplate" && name == "mariadb-backup-policy-template" &&
      section == "backupMethods:" && key == "mariadb-backup" {
        if (/^      [^ ]/) env = ($1 == "env:")
        if (/^        [^ ]/) tag = ($2 == "name:" && $3 == "IMAGE_TAG")
        if (/^          [^ ]/) source = ($1 == "valueFrom:")
        if (/^            [^ ]/) mapping = ($1 == "versionMapping:")
        if (!env || !tag || !source || !mapping) next
        if (/^              - /) {
          if ($2 != "serviceVersions:" || $3 !~ /^\["[^"]+"\]$/ || NF != 3)
            fail("Expected a single exact serviceVersion: " $0)
          version = substr($3, 3, length($3) - 4)
          mappings[version]++
        }
        if (/^                mappedValue:/) {
          if (!version || $2 != "\"" version "\"") fail("Wrong tag for " version)
          values[version]++
          version = ""
        }
      }

      END {
        if (quoted != 1) fail("Expected quoted IMAGE_TAG default 11.4")
        if (backup != 1 || restore != 1) fail("Both images must use :$(IMAGE_TAG)")
        n = split("10.6.15 11.4.5 11.4.8 11.4.10 11.8.4 12.0.2", required, " ")
        if (count != n) fail("Expected exactly six MariaDB releases")
        for (i = 1; i <= n; i++)
          if (!(required[i] in releases)) fail("Missing release " required[i])
        for (v in releases)
          if (releases[v] != 1 || mappings[v] != 1 || values[v] != 1)
            fail("Expected one release and one exact mapping for " v)
        for (v in mappings)
          if (!(v in releases)) fail("Unexpected mapping for " v)
        exit failed
      }
    ' "$manifest"
  }

  It "uses a quoted default and maps both tool images to each service version"
    When call check_versions
    The status should be success
    The output should equal ""
  End
End
