# shellcheck shell=sh

Describe "MySQL lifecycle client argv contract"
  repo_root() {
    printf "%s" "${SHELLSPEC_CWD:?}"
  }

  chart_path() {
    printf "%s/addons/mysql" "$(repo_root)"
  }

  helm_not_available() { ! command -v helm >/dev/null 2>&1; }
  Skip if "helm not available" helm_not_available

  extract_account_provision_script() {
    helm template test "$(chart_path)" --show-only "templates/$1" |
      awk '
        /^    accountProvision:$/ { in_action = 1 }
        in_action && /^          - \|$/ { in_script = 1; next }
        in_script && /^        targetPodSelector:/ { exit }
        in_script { sub(/^            /, ""); print }
      '
  }

  extract_readiness_script() {
    helm template test "$(chart_path)" --show-only "templates/$1" |
      awk '
        /^        readinessProbe:$/ { in_probe = 1 }
        in_probe && /^              - \|$/ { in_script = 1; next }
        in_script && /^          initialDelaySeconds:/ { exit }
        in_script { sub(/^                /, ""); print }
      '
  }

  # Synthetic fixture includes spaces, glob characters, both quotes, a dollar and a backslash.
  test_password="alpha beta[*]'\"\$\\&"

  run_with_mysql_capture() (
    mode=$1
    template=$2
    tmp_dir=$(mktemp -d) || exit 1
    trap 'rm -rf "$tmp_dir"' EXIT

    cat >"$tmp_dir/mysql" <<'SH'
#!/bin/sh
[ "$MYSQL_PWD" = "$MYSQL_ROOT_PASSWORD" ] || exit 80
[ "$1" = "--user=$MYSQL_ROOT_USER" ] && [ "$2" = "--port=3306" ] &&
  [ "$3" = "--host=127.0.0.1" ] || exit 81
if [ "$MODE" = account ]; then
  [ "$#" -eq 4 ] && [ "$4" = "--binary-mode" ] && [ "$(tail -n 1)" = 'SELECT 1;' ] || exit 82
else
  [ "$#" -eq 4 ] && [ "$4" = "--execute=SELECT 1;" ] || exit 83
fi
echo "$MODE"
exit "$MYSQL_RC"
SH
    chmod +x "$tmp_dir/mysql"

    if [ "$mode" = account ]; then
      script=$(extract_account_provision_script "$template")
    else
      script=$(extract_readiness_script "$template")
    fi

    PATH="$tmp_dir:$PATH" \
      MODE="$mode" MYSQL_RC="${3:-0}" \
      MYSQL_ROOT_USER='root user' \
      MYSQL_ROOT_PASSWORD="$test_password" \
      KB_ACCOUNT_STATEMENT='SELECT 1' \
      bash -x -c "$script" 2>"$tmp_dir/stderr"
    rc=$?
    [ ! -s "$tmp_dir/stderr" ] || exit 84
    exit "$rc"
  )

  It "keeps credentials and SQL out of accountProvision argv"
    When call run_with_mysql_capture account cmpd-mysql80.yaml
    The status should be success
    The output should equal account
  End

  It "keeps credentials and SQL out of ORC accountProvision argv"
    When call run_with_mysql_capture account cmpd-mysql80-orc.yaml
    The status should be success
    The output should equal account
  End

  It "keeps only the fixed query in ORC readiness and returns mysql status"
    When call run_with_mysql_capture readiness cmpd-mysql80-orc.yaml 37
    The status should equal 37
    The output should equal readiness
  End
End
