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

  It "rejects a flat volume before creating standalone directories"
    dir="$SHELLSPEC_TMPBASE/flat-standalone"
    mkdir -p "$dir/mysql"
    start_flat() {
      sed -n '/DATA_MOUNT is required}/,/^ *volumeMounts:/ { /volumeMounts:/d; p; }' "$cmpd" |
        DATA_MOUNT="$dir" "$BASH"
    }
    When run start_flat
    The status should equal 1
    The stderr should include "Legacy flat data found"
    The path "$dir/data" should not be exist
    The path "$dir/tmp" should not be exist
  End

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

  check_readiness() {
    awk '
      /^[[:space:]]*(livenessProbe|startupProbe):/ { forbidden++ }
      /^[[:space:]]*readinessProbe:/ { total++ }
      /^  [^ ]/ { runtime = ($1 == "runtime:") }
      /^    [^ ]/ { containers = ($1 == "containers:") }
      /^      - / { mariadb = ($2 == "name:" && $3 == "mariadb") }
      /^        [^ ]/ { probe = ($1 == "readinessProbe:") }
      !runtime || !containers || !mariadb || !probe { next }
      index($0, "cat /proc/net/tcp /proc/net/tcp6") { tables = 1 }
      /^                .*awk .*0A.*:0CEA/ { listener = 1 }
      /^          initialDelaySeconds: 5$/ { delay++ }
      /^          periodSeconds: 5$/ { period++ }
      /^          timeoutSeconds: 2$/ { timeout++ }
      /^          successThreshold: 1$/ { success++ }
      /^          failureThreshold: 3$/ { failure++ }
      END {
        exit !(total == 1 && !forbidden && tables && listener && delay == 1 &&
               period == 1 && timeout == 1 && success == 1 && failure == 1)
      }
    ' "$cmpd"
  }

  It "sets only the TCP 3306 readiness probe on mariadb"
    When call check_readiness
    The status should be success
  End

  It "uses the engine and temporary directories with or without TLS"
    When call grep -E 'DATA_MOUNT|/var/lib/mysql|/binlog' "$cmpd"
    The output should include 'name: DATA_MOUNT'
    The output should include 'value: "/var/lib/mysql"'
    The output should include '--ssl-ca=${DATA_MOUNT}/tls/ca.crt'
    The output should include '--ssl-cert=${DATA_MOUNT}/tls/tls.crt'
    The output should include '--ssl-key=${DATA_MOUNT}/tls/tls.key'
    The output should not include '/var/lib/mysql/tls'
    The output should not include '/binlog'
    The output should include 'mkdir -p "${DATA_MOUNT}/data" "${DATA_MOUNT}/tmp"'
  End

  It "sets datadir and tmpdir on both entrypoint invocations"
    When call awk '/--datadir=\$\{DATA_MOUNT\}\/data/ {d++} /--tmpdir=\$\{DATA_MOUNT\}\/tmp/ {t++} END {exit !(d==2 && t==2)}' "$cmpd"
    The status should be success
  End
End
