# shellcheck shell=sh

Describe "MariaDB container readiness"
  base="${SHELLSPEC_TMPBASE:?}/mariadb-readiness"

  render_definitions() {
    helm template mariadb "${SHELLSPEC_CWD:?}/addons/mariadb" > "$base.yaml" || return 1
    awk -v base="$base" '
      /^---$/ { kind = root = topology = ""; next }
      /^kind:/ { kind = $2 }
      /^[^ ]/ { root = $1 }
      kind == "ComponentDefinition" && root == "metadata:" && /^  name:/ {
        if ($2 ~ /^mariadb-[0-9]/) topology = "standalone"
        if ($2 ~ /^mariadb-replication-merged-/) topology = "replication"
        if ($2 ~ /^mariadb-galera-/) topology = "galera"
        count[topology]++
      }
      topology { print > (base "-" topology ".yaml") }
      END {
        exit !(count["standalone"] == 1 && count["replication"] == 1 && count["galera"] == 1)
      }
    ' "$base.yaml"
  }
  BeforeAll render_definitions

  # Validate the probe in its container and return the literal command body.
  read_probe() {
    awk '
      /^[[:space:]]*(livenessProbe|startupProbe):/ { forbidden++ }
      /^[[:space:]]*readinessProbe:/ { total++ }
      /^  [^ ]/ { runtime = ($1 == "runtime:") }
      /^    [^ ]/ { containers = ($1 == "containers:") }
      /^      - / { mariadb = ($2 == "name:" && $3 == "mariadb") }
      /^        [^ ]/ { probe = ($1 == "readinessProbe:") }
      !runtime || !containers || !mariadb || !probe { next }

      /^          initialDelaySeconds: 5$/ { delay++ }
      /^          periodSeconds: 5$/ { period++ }
      /^          timeoutSeconds: 2$/ { timeout++ }
      /^          successThreshold: 1$/ { success++ }
      /^          failureThreshold: 3$/ { failure++ }
      /^          [^ ]/ { inExec = ($1 == "exec:") }
      !inExec { next }
      /^            [^ ]/ { command = ($1 == "command:") }
      !command { next }
      /^              - / { args[++argc] = $2 }
      /^                / { script = script substr($0, 17) "\n" }
      END {
        if (forbidden || total != 1 || delay != 1 || period != 1 || timeout != 1 ||
            success != 1 || failure != 1 || argc != 3 || args[1] != "/bin/sh" ||
            args[2] != "-c" || args[3] != "|" ||
            !index(script, "cat /proc/net/tcp /proc/net/tcp6 2>/dev/null") ||
            !index(script, ":0CEA") || !index(script, "0A")) exit 1
        printf "%s", script
      }
    ' "$base-$1.yaml"
  }

  It "sets the same readiness probe only on mariadb in all three topologies"
    check_definitions() {
      standalone=$(read_probe standalone) || return 1
      replication=$(read_probe replication) || return 1
      galera=$(read_probe galera) || return 1
      [ "$standalone" = "$replication" ] && [ "$standalone" = "$galera" ]
    }
    When call check_definitions
    The status should be success
  End

  # Use a separate file prefix for each fixture, including deliberately missing tables.
  run_probe() {
    script=$(read_probe standalone) || return 2
    script=$(printf '%s\n' "$script" | awk -v prefix="$1" '{ gsub("/proc/net/", "./" prefix "-"); print }')
    cd "${SHELLSPEC_TMPBASE:?}" || return 2
    /bin/sh -c "$script"
  }

  header="sl local_address rem_address st"
  It "accepts an IPv4 wildcard listener"
    printf '%s\n' "$header" '0: 00000000:0CEA 00000000:0000 0A' > "$SHELLSPEC_TMPBASE/ipv4-tcp"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/ipv4-tcp6"
    When call run_probe ipv4
    The status should be success
  End

  It "accepts loopback so OrderedReady can start the next replica"
    printf '%s\n' "$header" '0: 0100007F:0CEA 00000000:0000 0A' > "$SHELLSPEC_TMPBASE/loopback-tcp"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/loopback-tcp6"
    When call run_probe loopback
    The status should be success
  End

  It "accepts an IPv6 listener with an empty IPv4 table"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/ipv6-tcp"
    printf '%s\n' "$header" '0: 00000000000000000000000000000000:0CEA 00000000000000000000000000000000:0000 0A' > "$SHELLSPEC_TMPBASE/ipv6-tcp6"
    When call run_probe ipv6
    The status should be success
  End

  It "silently accepts IPv4 when tcp6 is missing"
    printf '%s\n' "$header" '0: 00000000:0CEA 00000000:0000 0A' > "$SHELLSPEC_TMPBASE/only4-tcp"
    When call run_probe only4
    The status should be success
    The stderr should eq ""
  End

  It "rejects established connections, remote 3306 and listeners on 3501 or 3601"
    printf '%s\n' "$header" \
      '0: 0100007F:0CEA 0100007F:C001 01' \
      '1: 0100007F:C001 0100007F:0CEA 0A' \
      '2: 00000000:0DAD 00000000:0000 0A' \
      '3: 00000000:0E11 00000000:0000 0A' > "$SHELLSPEC_TMPBASE/other-tcp"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/other-tcp6"
    When call run_probe other
    The status should eq 1
  End

  It "stays unready during an upgrade with networking disabled"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/empty-tcp"
    printf '%s\n' "$header" > "$SHELLSPEC_TMPBASE/empty-tcp6"
    When call run_probe empty
    The status should eq 1
  End

  It "fails closed when both tables are missing"
    When call run_probe missing
    The status should eq 1
  End
End
