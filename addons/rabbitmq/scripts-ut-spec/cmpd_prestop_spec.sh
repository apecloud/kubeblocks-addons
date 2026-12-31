# shellcheck shell=bash

Describe "RabbitMQ preStop hook"
  render_prestop() {
    local chart="${RABBITMQ_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/rabbitmq}"
    helm dependency build "$chart" >/dev/null || return
    cmd=$(helm template rabbitmq "$chart" --show-only templates/cmpd.yaml |
      ruby -ryaml -e '
        runtime = YAML.load(STDIN.read).dig("spec", "runtime")
        abort "expected default termination grace period" if runtime.key?("terminationGracePeriodSeconds")
        containers = runtime.fetch("containers")
        rabbitmq = containers.find { |c| c["name"] == "rabbitmq" }
        args = rabbitmq.fetch("env").select { |e| e["name"] == "RABBITMQ_CTL_ERL_ARGS" }
        abort "expected CLI schedulers limited to +S 1:1" unless args.map { |e| e["value"] } == ["+S 1:1"]
        hooks = containers.select { |c| c.dig("lifecycle", "preStop") }
        abort "expected one container with preStop" unless hooks.size == 1
        command = hooks.first.dig("lifecycle", "preStop", "exec", "command")
        abort "expected /bin/bash -c with one argument" unless command.is_a?(Array) &&
          command.size == 3 && command.first(2) == ["/bin/bash", "-c"]
        print command.last
      ') || return
  }
  BeforeAll 'render_prestop'

  It "renders the complete preStop command"
    # Compare the literal hook without expanding it in the test shell.
    # shellcheck disable=SC2016
    The variable cmd should eq 'rabbitmq-upgrade await_online_quorum_plus_one -t 604800 && if [ "${RABBITMQ_VERSION%%.*}" = "3" ]; then rabbitmq-upgrade await_online_synchronized_mirror -t 604800; fi && rabbitmq-upgrade drain -t 604800'
  End

  It "renders valid Bash syntax"
    When run bash -n -c "$cmd"
    The status should be success
  End

  run_prestop() (
    tmp_dir=$(mktemp -d) || return
    trap 'rm -rf "$tmp_dir"' EXIT
    cat > "$tmp_dir/rabbitmq-upgrade" <<'BASH'
#!/bin/bash
echo "$1" >> "$UPGRADE_LOG"
failure="FAIL_$1"
exit "${!failure:-0}"
BASH
    chmod +x "$tmp_dir/rabbitmq-upgrade" || return
    export UPGRADE_LOG="$tmp_dir/calls"
    rc=0
    env PATH="$tmp_dir:$PATH" RABBITMQ_VERSION="$1" "${@:2}" bash -c "$cmd" || rc=$?
    cat "$UPGRADE_LOG"
    exit "$rc"
  )

  It "waits for synchronized mirrors before draining on 3.13.7"
    When call run_prestop 3.13.7
    The status should eq 0
    The output should eq "await_online_quorum_plus_one
await_online_synchronized_mirror
drain"
  End

  It "stops before drain when the mirror check fails on 3.8.34"
    When call run_prestop 3.8.34 FAIL_await_online_synchronized_mirror=69
    The status should eq 69
    The output should eq "await_online_quorum_plus_one
await_online_synchronized_mirror"
  End

  It "skips the mirror check on 4.2.1"
    When call run_prestop 4.2.1
    The status should eq 0
    The output should eq "await_online_quorum_plus_one
drain"
  End

  It "stops when the quorum check fails on 4.2.1"
    When call run_prestop 4.2.1 FAIL_await_online_quorum_plus_one=1
    The status should eq 1
    The output should eq "await_online_quorum_plus_one"
  End

  It "returns the drain failure on 4.0.9"
    When call run_prestop 4.0.9 FAIL_drain=2
    The status should eq 2
    The output should eq "await_online_quorum_plus_one
drain"
  End

  It "skips the mirror check when RABBITMQ_VERSION is empty"
    When call run_prestop ""
    The status should eq 0
    The output should eq "await_online_quorum_plus_one
drain"
  End
End
