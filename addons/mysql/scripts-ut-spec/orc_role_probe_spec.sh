# shellcheck shell=bash

Describe "MySQL Orchestrator role probe"
  setup_client() {
    client_dir=$(mktemp -d) || return
    export ORC_ROLE_PROBE_CLIENT_BIN="$client_dir/orchestrator-client"
    export KB_AGENT_POD_NAME=mysql-0
    export master=mysql-1:3306 members=mysql-0:3306
    export failed_query='' blocked_query='' client_warning=''
    cat > "$ORC_ROLE_PROBE_CLIENT_BIN" <<'STUB'
#!/bin/bash
if [[ "$2" = "$blocked_query" ]]; then
  echo "$2" > "${ORC_ROLE_PROBE_CLIENT_BIN%/*}/blocked"
  if [[ -n "${child_pid_file:-}" ]]; then
    (trap '' TERM; exec sleep 10) &
    echo "$!" > "$child_pid_file"
    wait "$!"
    exit $?
  fi
  exec sleep 10
fi
if [[ "$2" = "$failed_query" ]]; then
  echo "client failed: $2" >&2
  exit 23
fi
[[ -z "$client_warning" ]] || echo "$client_warning" >&2
case "$2" in
  which-cluster-master)
    [[ "$4" = "$KB_AGENT_POD_NAME" ]] || exit 2
    if [[ -n "${master_delay:-}" ]]; then sleep "$master_delay"; fi
    printf '%s\n' "$master" ;;
  which-cluster-instances)
    [[ "$4" = "${master%%:*}" ]] || exit 2
    printf '%s\n' "$members" ;;
  *) exit 2 ;;
esac
STUB
    chmod +x "$ORC_ROLE_PROBE_CLIENT_BIN"
  }
  BeforeEach 'setup_client'

  cleanup_client() {
    if [[ -s "$client_dir/child.pid" ]]; then
      kill -KILL "$(cat "$client_dir/child.pid")" 2>/dev/null || :
    fi
    rm -rf "$client_dir"
  }
  AfterEach 'cleanup_client'

  run_rendered_probe() {
    local probe
    probe=$(helm template mysql "${SHELLSPEC_CWD:?}/addons/mysql" --show-only templates/cmpd-mysql80-orc.yaml |
      ruby -ryaml -e '
        doc = YAML.safe_load(STDIN.read, aliases: true)
        probe = doc.fetch("spec").fetch("lifecycleActions").fetch("roleProbe").fetch("exec").fetch("command").fetch(2)
        puts probe.gsub("/kubeblocks/orchestrator-client", %q{"$ORC_ROLE_PROBE_CLIENT_BIN"})
                  .gsub("/orc-scripts/role-probe.sh", "bash ../scripts/orc-role-probe.sh")
      ') || return
    bash -c "$probe"
  }

  It "returns failure from the rendered ORC action when the master query fails"
    failed_query=which-cluster-master
    When call run_rendered_probe
    The status should be failure
    The stdout should be blank
    The stderr should include "client failed: which-cluster-master"
  End

  It "publishes primary and keeps client warnings on stderr"
    master=mysql-0:3306
    client_warning='transient client warning'
    When run bash ../scripts/orc-role-probe.sh
    The status should be success
    The stdout should equal "primary"
    The stderr should equal "transient client warning"
  End

  It "publishes secondary once when the local pod appears in the instance list"
    members=$'mysql-1:3306\nmysql-0:3306\nmysql-2:3306'
    When run bash ../scripts/orc-role-probe.sh
    The status should be success
    The stdout should equal "secondary"
  End

  Context "when topology is uncertain"
    Parameters
      'which-cluster-instances' 'mysql-1:3306' 'mysql-0:3306' 'cannot list replicas'
      'none'                    ''             'mysql-0:3306' 'master query returned empty output'
      'none'                    'mysql-1:3306' ''             'absent from Orchestrator topology'
      'none'                    'mysql-1:3306' 'mysql-2:3306' 'absent from Orchestrator topology'
    End
    It "fails with empty stdout for query [$1], master [$2], members [$3]"
      failed_query=$1
      master=$2
      members=$3
      When run bash ../scripts/orc-role-probe.sh
      The status should be failure
      The stdout should be blank
      The stderr should include "$4"
    End
  End

  use_fallback_path() {
    local tool
    probe_path="$client_dir/tools"
    mkdir "$probe_path" || return
    for tool in mktemp sleep cat rm; do
      ln -s "$(command -v "$tool")" "$probe_path/$tool" || return
    done
  }

  timed_probe() {
    local start=$SECONDS rc=0
    PATH="${probe_path:-$PATH}" /bin/bash ../scripts/orc-role-probe.sh || rc=$?
    elapsed=$((SECONDS - start))
    return "$rc"
  }

  Context "when the client hangs"
    Parameters
      'which-cluster-master'    'default'
      'which-cluster-instances' 'default'
      'which-cluster-master'    'fallback'
      'which-cluster-instances' 'fallback'
    End
    It "bounds a blocking $1 client using the $2 path"
      blocked_query=$1
      export ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS=1
      if [[ "$2" = fallback ]]; then use_fallback_path; fi
      When call timed_probe
      The status should be failure
      The stdout should be blank
      The stderr should include "rc=124"
      Assert [ "$elapsed" -lt 5 ]
    End
  End

  It "returns a fast secondary before the fallback watchdog deadline"
    export ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS=4
    use_fallback_path
    When call timed_probe
    The status should be success
    The stdout should equal "secondary"
    Assert [ "$elapsed" -lt 4 ]
  End

  # capture3 returns only after the probe exits and both output pipes reach EOF.
  capture_probe() {
    ruby -ropen3 -e '
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err, status = Open3.capture3({"PATH" => ARGV.fetch(0)}, "/bin/bash", "../scripts/orc-role-probe.sh")
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      File.write(ARGV.fetch(1), (elapsed * 1000).ceil)
      $stdout.write(out)
      $stderr.write(err)
      exit(status.exitstatus || 128 + status.termsig)
    ' "${probe_path:-$PATH}" "$client_dir/elapsed_ms"
  }

  child_has_exited() {
    local pid attempt
    read -r pid < "$child_pid_file" || return 1
    for attempt in {1..10}; do
      kill -0 "$pid" 2>/dev/null || return 0
      sleep 0.02
    done
    echo "client descendant $pid is still present" >&2
    return 1
  }

  Context "with one deadline for both Orchestrator queries"
    Parameters
      'default'
      'fallback'
    End
    It "fails before either query when the budget is already exhausted ($1)"
      if [[ "$1" = fallback ]]; then use_fallback_path; fi
      export ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS=0
      master=mysql-0:3306
      client_warning='unexpected client invocation'
      When call capture_probe
      The status should equal 1
      The stdout should be blank
      The stderr should include "rc=124"
      The stderr should not include "unexpected client invocation"
    End

    It "closes both output pipes before the probe timeout after a slow master lookup ($1)"
      if [[ "$1" = fallback ]]; then use_fallback_path; fi
      export master_delay=2 ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS=4
      blocked_query=which-cluster-instances
      When call capture_probe
      The status should equal 1
      The stdout should be blank
      The stderr should include "rc=124"
      The contents of file "$client_dir/blocked" should equal "which-cluster-instances"
      Assert [ "$(cat "$client_dir/elapsed_ms")" -lt 5000 ]
    End

    It "cleans up a TERM-resistant child of the timed-out client ($1)"
      if [[ "$1" = fallback ]]; then use_fallback_path; fi
      export child_pid_file="$client_dir/child.pid" ORC_ROLE_PROBE_CLIENT_TIMEOUT_SECONDS=1
      blocked_query=which-cluster-master
      When call capture_probe
      The status should equal 1
      The stdout should be blank
      The stderr should include "rc=124"
      Assert [ "$(cat "$client_dir/elapsed_ms")" -lt 5000 ]
      Assert child_has_exited
    End
  End
End
