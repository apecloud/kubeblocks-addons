# shellcheck shell=bash
# shellcheck disable=SC2016

Describe "NebulaGraph graphd postProvision"
  build_chart_dependencies() {
    helm dependency build --skip-refresh .. >/dev/null
  }
  BeforeAll 'build_chart_dependencies'

  setup_console() {
    fixture=$(mktemp -d)
    helm template kb-addon-nebula .. --show-only templates/cmpd-graphd.yaml | ruby -ryaml -e '
      command = YAML.load($stdin.read).dig("spec", "lifecycleActions", "postProvision", "exec", "command")
      puts command.fetch(2).gsub("/usr/local/bin/nebula-console", "./console")
    ' > "$fixture/action.sh" || return 1
    cat > "$fixture/console" <<'SH'
#!/bin/sh
echo "private console diagnostic" >&2
statement_error() {
  echo "[ERROR (-1005)]: private statement diagnostic"
  exit 0
}
[ "$1" = --addr ] && [ "$3" = --port ] &&
  [ "$5" = --user ] && [ "$6" = root ] &&
  [ "$7" = --password ] && [ "$9" = -e ] || exit 1
case "$8:${10}" in
  "$NEBULA_ROOT_PASSWORD:ALTER USER root WITH PASSWORD '${NEBULA_ROOT_PASSWORD}';")
    echo alter-target >> calls
    case "$scenario" in
      initialized|noauth_transient|first_error) ;;
      noauth_retry_error) statement_error ;;
      *) [ -f changed ] || exit 1 ;;
    esac
    ;;
  "nebula:ALTER USER root WITH PASSWORD '${NEBULA_ROOT_PASSWORD}';")
    echo alter >> calls
    case "$scenario" in
      initial|noauth) ;;
      first_error) statement_error ;;
      concurrent) touch changed; exit 1 ;;
      *) exit 1 ;;
    esac
    ;;
  *) echo unexpected >> calls; exit 1 ;;
esac
printf 'Execution succeeded (time spent 123µs/1.2ms)\nMon, 02 Jan 2006 15:04:05 UTC\n\n'
SH
    chmod +x "$fixture/console"
  }

  BeforeEach 'setup_console'
  AfterEach 'rm -rf "$fixture"'

  run_action() (
    cd "$fixture" || exit 1
    SVC_NAME=graphd SVC_PORT=9669 NEBULA_ROOT_PASSWORD='test&only' scenario="$1" /bin/sh action.sh
  )

  It "initializes root with a single successful ALTER"
    When call run_action initial
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq "alter"
  End

  It "accepts the generated credential on retry after ALTER fails"
    When call run_action initialized
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "accepts a concurrent change even when ALTER fails"
    When call run_action concurrent
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "fails when both credentials are denied"
    When call run_action denied
    The status should eq 1
    The stdout should be blank
    The stderr should eq "root password initialization failed"
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "retries ALTER after a transient connection failure with authentication disabled"
    When call run_action noauth_transient
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "retries when the first ALTER reports a statement error with exit status zero"
    When call run_action first_error
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "fails when authentication is disabled and the retry reports an error with exit status zero"
    When call run_action noauth_retry_error
    The status should eq 1
    The stdout should be blank
    The stderr should eq "root password initialization failed"
    The contents of file "$fixture/calls" should eq $'alter\nalter-target'
  End

  It "still runs ALTER when authentication is disabled"
    When call run_action noauth
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$fixture/calls" should eq "alter"
  End
End
