# shellcheck shell=sh
Describe "MariaDB action images"
  manifest="${SHELLSPEC_TMPBASE:?}/mariadb-action-images.yaml"
  render_chart() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" \
      --set-string image.registry=registry.example.org:5000 > "$manifest" || return 1
  }
  BeforeAll render_chart

  check_images() {
    awk -v check="$1" '
      function fail(message) { print message; failed = 1 }
      /^[[:space:]]*#/ || !NF { next }
      /^---$/ { kind = section = ""; execDepth = 0; next }
      /^kind:/ { kind = $2; if (kind == "ComponentDefinition") definitions++ }
      /^[^ ]/ { root = $1; next }
      kind == "ComponentDefinition" && root == "metadata:" && /^  name:/ {
        name[definitions] = $2
      }
      root != "spec:" { next }
      /^  [^ ]/ { section = $1 }

      kind == "ComponentDefinition" {
        depth = index($0, $1)
        if (depth <= execDepth) execDepth = 0
        if ($1 == "exec:") execDepth = depth
        if (execDepth && $1 == "image:") pinned[definitions] = $2

        if (section != "lifecycleActions:") next
        if (/^    [^ ]/) {
          action = $1
          sub(/:$/, "", action)
          actions[action] = 1
        }
        if (/^      exec:/) hasExec[definitions] = 1
      }

      kind == "ComponentVersion" && section == "releases:" {
        if (/^    - name:/) releases++
        if (/^      serviceVersion:/) version[releases] = $2
        if (/^      [^ ]/) inImages = ($1 == "images:")
        if (inImages && /^        [^ ]/) {
          key = $1
          sub(/:$/, "", key)
          images[releases, key] = $2
        }
      }

      END {
        if (definitions != 3 || !releases) {
          print "Expected three ComponentDefinitions and at least one release"
          exit 1
        }
        for (d = 1; d <= definitions; d++) {
          if (check == "exec" && d in pinned)
            fail(name[d] " pins an exec image " pinned[d])
          if (check == "coverage" && !hasExec[d])
            fail(name[d] " has no exec lifecycle action")
        }
        split("accountProvision roleProbe memberJoin memberLeave switchover", required, " ")
        for (r = 1; r <= releases; r++) {
          if (check == "alignment") {
            img = images[r, "mariadb"]
            tag = ""
            if (index(img, ":") > 0) {
              tag = img
              sub(/^.*:/, "", tag)
            }
            if (tag == "" || tag != version[r])
              fail("Expected the engine tag to match " version[r] ", got " img)
            for (i in required)
              if (images[r, required[i]] != img)
                fail(version[r] " expects " required[i] " to use " img)
          }
          if (check == "coverage")
            for (action in actions)
              if (!length(images[r, action]))
                fail(version[r] " has no image for " action)
        }
        exit failed
      }
    ' "$manifest"
  }

  It "leaves exec images unset in every ComponentDefinition"
    When call check_images exec
    The status should be success
    The output should equal ""
  End

  It "uses each service version for the engine and all five action images"
    When call check_images alignment
    The status should be success
    The output should equal ""
  End

  It "provides an exec action per topology and covers every declared action in every release"
    When call check_images coverage
    The status should be success
    The output should equal ""
  End
End
