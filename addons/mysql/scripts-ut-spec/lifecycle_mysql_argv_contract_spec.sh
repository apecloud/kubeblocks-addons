# shellcheck shell=bash

Describe "MySQL lifecycle client argv contract"
  Include "${SHELLSPEC_CWD:?}/addons/mysql/scripts-ut-spec/mysql_lifecycle_contract_helper.sh"
  Skip if "helm not available" helm_not_available

  export KB_ACCOUNT_STATEMENT='SELECT 1'

  It "keeps credentials and SQL out of accountProvision argv"
    When call run_mysql_contract cmpd-mysql80.yaml account 0 'SELECT 1;'
    The status should be success
    The output should equal account
  End

  It "keeps credentials and SQL out of ORC accountProvision argv"
    When call run_mysql_contract cmpd-mysql80-orc.yaml account 0 'SELECT 1;'
    The status should be success
    The output should equal account
  End

  It "keeps only the fixed query in ORC readiness and returns mysql status"
    When call run_mysql_contract cmpd-mysql80-orc.yaml readiness 37
    The status should equal 37
    The output should equal readiness
  End
End
