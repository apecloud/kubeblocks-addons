# shellcheck shell=sh

Describe "MariaDB standalone role probe"
  manifest="${SHELLSPEC_TMPBASE:?}/mariadb-standalone.yaml"
  cmpd="${SHELLSPEC_TMPBASE:?}/mariadb-standalone-cmpd.yaml"

  render_standalone() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" > "$manifest" || return 1
    awk '
      /^---$/ { kind = root = ""; selected = 0; next }
      /^kind:/ { kind = $2 }
      /^[^ ]/ { root = $1 }
      kind == "ComponentDefinition" && root == "metadata:" && /^  name:/ && $2 ~ /^mariadb-[0-9]/ {
        selected = 1
        matches++
      }
      selected && root == "spec:" { print }
      END { exit (matches != 1) }
    ' "$manifest" > "$cmpd"
  }
  BeforeAll render_standalone

  check_roles() {
    awk '
      /^  [^ ]/ { section = $1 }
      section == "roles:" {
        if ($1 == "-") { roles++; primary = ($2 == "name:" && $3 == "primary") }
        if ($1 == "updatePriority:") priority = $2
        if ($1 == "participatesInQuorum:") quorum = $2
        if ($1 == "isExclusive:") exclusive = $2
      }
      section == "available:" && $1 == "withRole:" { available = $2 }
      END {
        exit !(roles == 1 && primary && priority == 1 && quorum == "false" &&
               exclusive == "false" && available == "primary")
      }
    ' "$cmpd"
  }

  check_actions() {
    awk '
      /^[[:space:]]*#/ || !NF { next }
      /^  [^ ]/ { section = $1 }
      section != "lifecycleActions:" { next }
      /^  lifecycleActions:/ { blocks++ }
      /^    [^ ]/ { action = $1 }
      /^    accountProvision:/ { accounts++ }
      /^    roleProbe:/ { probes++ }
      action != "roleProbe:" { next }

      /^      periodSeconds:/ { period = $2 }
      /^      timeoutSeconds:/ { timeout = $2 }
      /^      [^ ]/ { inExec = ($1 == "exec:"); command = 0 }
      !inExec { next }
      /^        (image|container):/ { exit 1 }
      /^        [^ ]/ { command = ($1 == "command:") }
      command && /MARIADB_STANDALONE_PROC_NET_DIR/ { procNet = 1 }
      command && /:0CEA/ { port = 1 }
      END {
        if (blocks != 1 || accounts != 1 || probes != 1 ||
            period != 3 || timeout != 2 || !procNet || !port) exit 1
      }
    ' "$cmpd"
  }

  It "requires the single non-exclusive, non-quorum primary role for availability"
    When call check_roles
    The status should be success
  End

  It "keeps accountProvision and the inline kbagent roleProbe in one lifecycleActions block"
    When call check_actions
    The status should be success
  End

  It "leaves Kubernetes probes unset"
    When run awk '/^[[:space:]]*(readinessProbe|livenessProbe|startupProbe):/ { print }' "$cmpd"
    The status should be success
    The output should eq ""
  End
End
