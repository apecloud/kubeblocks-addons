# shellcheck shell=bash

helm_not_available() { ! command -v helm >/dev/null 2>&1; }

extract_mysql_script() {
  helm template test "${SHELLSPEC_CWD:?}/addons/mysql" --show-only "templates/$1" |
    ruby -ryaml -e '
      spec = YAML.safe_load(STDIN.read, aliases: true).fetch("spec")
      action = if ARGV.first == "account"
        spec.fetch("lifecycleActions").fetch("accountProvision")
      else
        mysql = spec.fetch("runtime").fetch("containers").find { |c| c["name"] == "mysql" }
        mysql.fetch("readinessProbe")
      end
      puts action.fetch("exec").fetch("command").last
    ' "$2"
}

run_mysql_contract() (
  script=$(extract_mysql_script "$1" "$2") || exit 1
  tmp_dir=$(mktemp -d) || exit 1
  trap 'rm -rf "$tmp_dir"' EXIT

  export MODE=$2 MYSQL_RC=$3
  if [ "$MODE" = account ]; then
    export EXPECTED_SQL_FILE="$tmp_dir/expected.sql"
    printf '%s\n' "SET SESSION sql_mode = CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'NO_BACKSLASH_ESCAPES');" "$4" >"$EXPECTED_SQL_FILE"
  fi

  cat >"$tmp_dir/mysql" <<'SH'
#!/bin/sh
echo "$MODE"
[ "$MYSQL_PWD" = "$MYSQL_ROOT_PASSWORD" ] || exit 80
[ "$#" -eq 4 ] && [ "$1" = "--user=$MYSQL_ROOT_USER" ] &&
  [ "$2" = "--port=3306" ] && [ "$3" = "--host=127.0.0.1" ] || exit 81
if [ "$MODE" = account ]; then
  [ "$4" = "--binary-mode" ] && cmp -s "$EXPECTED_SQL_FILE" - || exit 82
else
  [ "$4" = "--execute=SELECT 1;" ] || exit 83
fi
exit "$MYSQL_RC"
SH
  chmod +x "$tmp_dir/mysql"

  # Synthetic credentials exercise argument boundaries and shell metacharacters.
  PATH="$tmp_dir:$PATH" MYSQL_ROOT_USER='root user' MYSQL_ROOT_PASSWORD="alpha beta[*]'\"\$\\&" \
    "${SHELLSPEC_SHELL:-bash}" -x -c "$script" 2>"$tmp_dir/stderr"
  rc=$?
  [ ! -s "$tmp_dir/stderr" ] || exit 84
  exit "$rc"
)
