# shellcheck shell=bash

Describe "MySQL accountProvision SQL literals"
  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available

  Parameters
    cmpd-mysql80.yaml
    cmpd-mysql80-orc.yaml
  End

  run_account_provision() (
    template=$1
    suffix=$2
    export CREATE_RC=$3
    tmp_dir=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmp_dir"' EXIT

    script=$(helm template test "${SHELLSPEC_CWD:?}/addons/mysql" --show-only "templates/$template" |
      ruby -ryaml -e 'puts YAML.safe_load(STDIN.read, aliases: true).fetch("spec").fetch("lifecycleActions").fetch("accountProvision").fetch("exec").fetch("command").last') || exit 1

    # Adjacent backslash/quote, a literal placeholder and a trailing backslash.
    IFS= read -r KB_ACCOUNT_PASSWORD <<'PASSWORD'
a \'b"&${KB_ACCOUNT_NAME}\
PASSWORD
    IFS= read -r expected_password <<'SQL'
a \''b"&${KB_ACCOUNT_NAME}\
SQL
    if [ "${4:-}" = crlf ]; then
      KB_ACCOUNT_PASSWORD=$(printf 'a\r\nb')
      expected_password=$'a\x0d\x0ab'
    fi
    export KB_ACCOUNT_PASSWORD
    export KB_ACCOUNT_NAME=kbprobe MYSQL_ROOT_USER=root MYSQL_ROOT_PASSWORD='test root'
    export KB_ACCOUNT_STATEMENT="CREATE USER \${KB_ACCOUNT_NAME} IDENTIFIED BY '\${KB_ACCOUNT_PASSWORD}'; GRANT SELECT ON \${ALL_DB} TO \${KB_ACCOUNT_NAME}${suffix}"
    export EXPECTED_SQL_FILE="$tmp_dir/expected.sql"
    printf '%s\n' "SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'NO_BACKSLASH_ESCAPES');
CREATE USER kbprobe IDENTIFIED BY '${expected_password}'; GRANT SELECT ON *.* TO kbprobe;" >"$EXPECTED_SQL_FILE"
    export CALLS="$tmp_dir/calls"
    cat >"$tmp_dir/mysql" <<'SH'
#!/bin/sh
echo create >>"$CALLS"
[ "$#" -eq 4 ] && [ "$1" = "--user=$MYSQL_ROOT_USER" ] &&
  [ "$2" = "--port=3306" ] && [ "$3" = "--host=127.0.0.1" ] && [ "$4" = "--binary-mode" ] || exit 80
[ "$MYSQL_PWD" = "$MYSQL_ROOT_PASSWORD" ] || exit 81
cmp -s "$EXPECTED_SQL_FILE" - || exit 82
exit "$CREATE_RC"
SH
    chmod +x "$tmp_dir/mysql"
    PATH="$tmp_dir:$PATH" bash -x -c "$script" 2>"$tmp_dir/stderr"
    rc=$?
    # The shim is silent. Any trace from the credential-bearing script is unexpected.
    [ ! -s "$tmp_dir/stderr" ] || exit 83
    paste -sd, "$CALLS"
    exit "$rc"
  )

  It "doubles only quotes and preserves backslashes in one session in $1"
    When call run_account_provision "$1" ';' 0
    The status should be success
    The output should equal 'create'
  End

  It "preserves CRLF bytes in the password with binary mode in $1"
    When call run_account_provision "$1" ';' 0 crlf
    The status should be success
    The output should equal 'create'
  End

  It "terminates an unterminated statement in $1"
    When call run_account_provision "$1" '' 0
    The status should be success
    The output should equal 'create'
  End

  It "propagates the provisioning failure in $1"
    When call run_account_provision "$1" ';' 42
    The status should equal 42
    The output should equal 'create'
  End
End
