# shellcheck shell=bash

Describe "RabbitMQ startup logging"
  render_startup() {
    local chart="${RABBITMQ_CHART_PATH:-${SHELLSPEC_CWD:?}/addons/rabbitmq}"
    helm dependency build "$chart" >/dev/null || return
    startup_tail=$(helm template rabbitmq "$chart" --show-only templates/script-template.yaml |
      ruby -ryaml -e 'puts YAML.load(STDIN.read).fetch("data").fetch("startup.sh").lines.last(2)')
  }
  BeforeAll 'render_startup'

  It "renders the log override removal immediately before starting RabbitMQ"
    The variable startup_tail should eq "unset RABBITMQ_LOGS
exec /opt/rabbitmq/sbin/rabbitmq-server"
  End

  check_log_environment() (
    unset RABBITMQ_LOGS
    if [ "$#" -gt 0 ]; then
      export RABBITMQ_LOGS="$1"
    fi
    # Run only the final two lines, replacing the server with an environment check.
    printf '%s\n' "$startup_tail" |
      sed 's|^exec .*$|test -z "${RABBITMQ_LOGS+x}"|' | sh -e
  )

  It "clears the stdout override inherited from older images"
    When call check_log_environment -
    The status should be success
  End

  It "continues under set -e when RABBITMQ_LOGS is already unset"
    When call check_log_environment
    The status should be success
  End
End
