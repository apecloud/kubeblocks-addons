# shellcheck shell=bash

Describe "MySQL accountProvision SQL literals"
  Include "${SHELLSPEC_CWD:?}/addons/mysql/scripts-ut-spec/mysql_lifecycle_contract_helper.sh"
  Skip if "helm not available" helm_not_available

  Parameters
    cmpd-mysql80.yaml
    cmpd-mysql80-orc.yaml
  End

  run_account_provision() (
    # Adjacent backslash/quote, a literal placeholder and a trailing backslash.
    IFS= read -r KB_ACCOUNT_PASSWORD <<'PASSWORD'
a \'b"&${KB_ACCOUNT_NAME}\
PASSWORD
    IFS= read -r expected_password <<'SQL'
a \''b"&${KB_ACCOUNT_NAME}\
SQL
    if [ "${4:-}" = replacement ]; then
      KB_ACCOUNT_PASSWORD='a&b\&c\d\\e${ALL_DB}${KB_ACCOUNT_NAME}${KB_ACCOUNT_PASSWORD}'
      expected_password=$KB_ACCOUNT_PASSWORD
    elif [ "${4:-}" = crlf ]; then
      KB_ACCOUNT_PASSWORD=$(printf 'a\r\nb')
      expected_password=$'a\x0d\x0ab'
    fi
    export KB_ACCOUNT_PASSWORD KB_ACCOUNT_NAME=kbprobe
    export KB_ACCOUNT_STATEMENT="CREATE USER \${KB_ACCOUNT_NAME} IDENTIFIED BY '\${KB_ACCOUNT_PASSWORD}'; GRANT SELECT ON \${ALL_DB} TO \${KB_ACCOUNT_NAME}$2"
    run_mysql_contract "$1" account "$3" \
      "CREATE USER kbprobe IDENTIFIED BY '${expected_password}'; GRANT SELECT ON *.* TO kbprobe;"
  )

  It "doubles only quotes and preserves backslashes in one session in $1"
    When call run_account_provision "$1" ';' 0
    The status should be success
    The output should equal 'account'
  End

  It "keeps ampersands, backslashes and placeholder text literal in $1"
    When call run_account_provision "$1" ';' 0 replacement
    The status should be success
    The output should equal 'account'
  End

  It "preserves CRLF bytes in the password with binary mode in $1"
    When call run_account_provision "$1" ';' 0 crlf
    The status should be success
    The output should equal 'account'
  End

  It "terminates an unterminated statement in $1"
    When call run_account_provision "$1" '' 0
    The status should be success
    The output should equal 'account'
  End

  It "propagates the provisioning failure in $1"
    When call run_account_provision "$1" ';' 42
    The status should equal 42
    The output should equal 'account'
  End
End
