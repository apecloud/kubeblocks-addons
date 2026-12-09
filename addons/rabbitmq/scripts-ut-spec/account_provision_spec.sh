# shellcheck shell=bash disable=SC2016

Describe "RabbitMQ root password rotation"
  script=../scripts/account-provision.sh

  setup() {
    export KB_ACCOUNT_NAME=root
    export KB_ACCOUNT_PASSWORD='-rotated $value * " & \'
    export KB_ACCOUNT_STATEMENT='rabbitmqctl change_password ${KB_ACCOUNT_NAME} ${KB_ACCOUNT_PASSWORD}'
    export RABBITMQ_NODENAME=rabbit@rmq-0.rmq-headless.demo
    calls_file=$(mktemp "${SHELLSPEC_TMPBASE}/rabbitmqctl.XXXXXX")
    export calls_file
  }
  BeforeEach setup

  Mock rabbitmqctl
    printf '%s\n' "$5" >> "$calls_file"
    # Simulate CLI diagnostics that include credentials on either stream.
    printf '%s\n' "$KB_ACCOUNT_PASSWORD"
    printf '%s\n' "$KB_ACCOUNT_PASSWORD" >&2
    [ "$#" -eq 8 ] &&
      [ "$1" = --longnames ] && [ "$2" = -q ] && [ "$3" = -n ] &&
      [ "$4" = "$RABBITMQ_NODENAME" ] && [ "$6" = -- ] &&
      [ "$7" = "$KB_ACCOUNT_NAME" ] && [ "$8" = "$KB_ACCOUNT_PASSWORD" ] &&
      [ "$5" != "${fail_command:-}" ]
  End

  It "changes and verifies a leading-dash password with spaces and shell metacharacters"
    When run sh "$script"
    The status should be success
    The stdout should be blank
    The stderr should be blank
    The contents of file "$calls_file" should eq "change_password
authenticate_user"
  End

  It "stops before authenticating if the password update fails"
    export fail_command=change_password
    When run sh "$script"
    The status should eq 1
    The stdout should be blank
    The stderr should eq "RabbitMQ password update failed"
    The contents of file "$calls_file" should eq "change_password"
  End

  It "reports failure when the updated password cannot authenticate"
    export fail_command=authenticate_user
    When run sh "$script"
    The status should eq 1
    The stdout should be blank
    The stderr should eq "RabbitMQ password verification failed"
    The contents of file "$calls_file" should eq "change_password
authenticate_user"
  End

  Context "with missing input"
    Parameters
      KB_ACCOUNT_NAME
      KB_ACCOUNT_PASSWORD
      RABBITMQ_NODENAME
    End

    It "rejects a missing $1 before calling RabbitMQ"
      unset "$1"
      When run sh "$script"
      The status should eq 1
      The stdout should be blank
      The stderr should eq "$1 is required"
      The file "$calls_file" should be empty file
    End
  End

  Context "with an invalid statement"
    Parameters
      empty ""
      unsupported "rabbitmqctl add_user"
    End

    It "rejects an $1 statement before calling RabbitMQ"
      export KB_ACCOUNT_STATEMENT="$2"
      When run sh "$script"
      The status should eq 1
      The stdout should be blank
      The stderr should eq "Unsupported RabbitMQ account statement"
      The file "$calls_file" should be empty file
    End
  End

  It "leaves runtime password updates to the account action"
    When call grep -E 'change_password|account-provision\.sh' ../scripts/startup.sh
    The status should eq 1
    The stdout should be blank
  End
End
