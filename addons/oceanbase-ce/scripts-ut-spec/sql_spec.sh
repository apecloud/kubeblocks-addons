# shellcheck shell=bash

Describe "OceanBase CE SQL client selection"
  # The sourced script calls these client stubs indirectly.
  # shellcheck disable=SC2329
  run_sql() (
    set -u
    local available="$1"
    export OB_MYSQL_BIN="$2"
    shift 2
    command() { [[ "$1" == -v && " $available " == *" $2 "* ]]; }
    mysql() { printf 'mysql|%s' "$1"; }
    obclient() { printf '%s|' "$@"; }
    function /usr/bin/mysql { printf '/usr/bin/mysql|%s' "$1"; }
    function /u01/obclient/bin/obclient { printf '/u01/obclient/bin/obclient|%s' "$1"; }
    function /kb_tools/obtools { printf '%s|' "$@"; }
    function /custom/obtools { printf 'custom|'; printf '%s|' "$@"; }
    function /custom/client { printf '%s|' "$@"; }

    # shellcheck disable=SC1091
    source ../scripts/sql.sh
    _ob_sql host root 2881 "$@"
  )

  It "prefers mysql on PATH"
    When call run_sql "mysql /usr/bin/mysql obclient" "" "" "" "SELECT 1"
    The output should eq "mysql|-hhost"
  End

  It "prefers absolute mysql to obclient"
    When call run_sql "/usr/bin/mysql obclient" "" "" "" "SELECT 1"
    The output should eq "/usr/bin/mysql|-hhost"
  End

  It "uses obclient before obtools and preserves the query and batch arguments"
    When call run_sql "obclient /u01/obclient/bin/obclient /kb_tools/obtools" "" "a b" oceanbase 'SELECT * FROM DBA_OB_SERVERS\G' batch
    The output should eq '-hhost|-uroot|-P2881|-A|-pa b|-Doceanbase|-B|-e|SELECT * FROM DBA_OB_SERVERS\G|'
  End

  It "finds obclient outside PATH before obtools"
    When call run_sql "/u01/obclient/bin/obclient /kb_tools/obtools" "" "" "" "SELECT 1"
    The output should eq "/u01/obclient/bin/obclient|-hhost"
  End

  It "honors a custom client and omits empty options"
    When call run_sql mysql /custom/client "" "" "SELECT 1"
    The output should eq "-hhost|-uroot|-P2881|-A|-e|SELECT 1|"
  End

  It "falls back to obtools execute and strips the trailing vertical terminator"
    When call run_sql /kb_tools/obtools "" pass db 'SELECT 1\G' batch
    The output should eq "execute|--host|host|-u|root|-P|2881|-p|pass|-D|db|-e|SELECT 1|"
  End

  It "recognizes obtools at an overridden path"
    When call run_sql mysql /custom/obtools "" "" "SELECT 1"
    The output should eq "custom|execute|--host|host|-u|root|-P|2881|-e|SELECT 1|"
  End

  It "fails when no client is available"
    When call run_sql "" "" "" "" "SELECT 1"
    The status should be failure
    The stderr should include "No MySQL client available"
  End
End
