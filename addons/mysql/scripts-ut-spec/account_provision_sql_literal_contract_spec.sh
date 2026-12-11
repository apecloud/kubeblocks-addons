# shellcheck shell=bash

Describe "MySQL accountProvision SQL literals"
  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available

  Parameters
    cmpd-mysql80.yaml ''
    cmpd-mysql80-orc.yaml ';'
  End

  run_account_provision() (
    template=$1
    suffix=$2
    scenario=$3
    tmp_dir=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmp_dir"' EXIT

    script=$(helm template test "${SHELLSPEC_CWD:?}/addons/mysql" --show-only "templates/$template" |
      ruby -ryaml -e 'puts YAML.safe_load(STDIN.read, aliases: true).fetch("spec").fetch("lifecycleActions").fetch("accountProvision").fetch("exec").fetch("command").last') || exit 1

    # Adjacent backslash/quote, a literal placeholder and a trailing backslash.
    IFS= read -r KB_ACCOUNT_PASSWORD <<'PASSWORD'
a \'b"&${KB_ACCOUNT_NAME}\
PASSWORD
    IFS= read -r expected_password <<'SQL'
a \\''b"&${KB_ACCOUNT_NAME}\\
SQL
    MODE=STRICT_TRANS_TABLES
    PROBE_RC=0
    CREATE_RC=0
    case "$scenario" in
      literal_backslashes)
        MODE=STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES,ANSI_QUOTES
        IFS= read -r expected_password <<'SQL'
a \''b"&${KB_ACCOUNT_NAME}\
SQL
        ;;
      probe_failure) PROBE_RC=37 ;;
      create_failure) CREATE_RC=42 ;;
      no_backslash)
        KB_ACCOUNT_PASSWORD="pa'ss"
        expected_password="pa''ss"
        ;;
    esac
    export KB_ACCOUNT_PASSWORD MODE PROBE_RC CREATE_RC
    export KB_ACCOUNT_NAME=kbprobe MYSQL_ROOT_USER=root MYSQL_ROOT_PASSWORD='test root'
    export KB_ACCOUNT_STATEMENT="CREATE USER \${KB_ACCOUNT_NAME} IDENTIFIED BY '\${KB_ACCOUNT_PASSWORD}'; GRANT SELECT ON \${ALL_DB} TO \${KB_ACCOUNT_NAME};"
    export EXPECTED_SQL="CREATE USER kbprobe IDENTIFIED BY '${expected_password}'; GRANT SELECT ON *.* TO kbprobe;${suffix}"
    export CALLS="$tmp_dir/calls"
    touch "$CALLS"
    cat >"$tmp_dir/mysql" <<'SH'
#!/bin/sh
[ "$1" = "--user=$MYSQL_ROOT_USER" ] && [ "$2" = "--password=$MYSQL_ROOT_PASSWORD" ] &&
  [ "$3" = "--port=3306" ] && [ "$4" = "--host=127.0.0.1" ] || exit 80
shift 4
if [ "$1" = "--batch" ]; then
  echo probe >>"$CALLS"
  [ "$#" -eq 3 ] && [ "$2" = "--skip-column-names" ] && [ "$3" = "--execute=SELECT @@SESSION.sql_mode" ] || exit 81
  printf '%s\n' "$MODE"
  exit "$PROBE_RC"
fi
echo create >>"$CALLS"
[ "$#" -eq 1 ] && [ "$1" = "--execute=$EXPECTED_SQL" ] || exit 82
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

  It "doubles backslashes and quotes with backslash escapes enabled in $1"
    When call run_account_provision "$1" "$2" escaped_backslashes
    The status should be success
    The output should equal 'probe,create'
  End

  It "preserves backslashes under NO_BACKSLASH_ESCAPES in $1"
    When call run_account_provision "$1" "$2" literal_backslashes
    The status should be success
    The output should equal 'probe,create'
  End

  It "stops with the probe status on sql_mode lookup failure in $1"
    When call run_account_provision "$1" "$2" probe_failure
    The status should equal 37
    The output should equal 'probe'
  End

  It "propagates the provisioning failure in $1"
    When call run_account_provision "$1" "$2" create_failure
    The status should equal 42
    The output should equal 'probe,create'
  End

  It "skips the mode lookup for a password without a backslash in $1"
    When call run_account_provision "$1" "$2" no_backslash
    The status should be success
    The output should equal 'create'
  End
End
