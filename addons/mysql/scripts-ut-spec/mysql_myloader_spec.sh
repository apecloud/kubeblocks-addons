# shellcheck shell=bash

Describe 'MySQL logical restore credentials'
  setup_restore() {
    scratch=$(mktemp -d)
    export scratch
    export DP_BACKUP_INFO_FILE="$scratch/progress" DP_BACKUP_NAME=test
    export DP_DB_HOST=mysql DP_DB_PORT=3306
    unset DP_DB_USER DP_DB_PASSWORD MYSQL_ADMIN_USER MYSQL_ADMIN_PASSWORD
    datasafed() { touch "$scratch/pulled"; }
    myloader() { printf '%s\0' "$@" >"$scratch/args"; }
    export -f datasafed myloader
  }
  BeforeEach 'setup_restore'
  AfterEach 'rm -rf "$scratch"'

  run_restore() {
    local name
    for name in "$@"; do
      export "$name=fixture $name"
    done
    bash "${SHELLSPEC_CWD:?}/addons/mysql/dataprotection/mysql-myloader.sh" >"$scratch/log" 2>&1
  }

  check_pair() {
    local source=$1
    shift
    run_restore "$@" || return 1
    ruby -e '
      args = File.binread(ARGV[0]).split("\0")
      %w[-u -p].zip(%w[USER PASSWORD]).each do |option, field|
        index = args.index(option)
        exit 1 unless args.count(option) == 1 && args[index + 1] == "fixture #{ARGV[1]}_#{field}"
      end
    ' "$scratch/args" "$source"
  }

  Context 'when a complete pair is available'
    Parameters
      DP_DB DP_DB_USER DP_DB_PASSWORD
      DP_DB DP_DB_USER DP_DB_PASSWORD MYSQL_ADMIN_USER MYSQL_ADMIN_PASSWORD
      MYSQL_ADMIN MYSQL_ADMIN_USER MYSQL_ADMIN_PASSWORD
      MYSQL_ADMIN DP_DB_USER MYSQL_ADMIN_USER MYSQL_ADMIN_PASSWORD
      MYSQL_ADMIN DP_DB_PASSWORD MYSQL_ADMIN_USER MYSQL_ADMIN_PASSWORD
    End
    It 'passes the selected username and password as individual arguments'
      When call check_pair "$@"
      The status should be success
    End
  End

  check_missing_pair() {
    local name
    if run_restore "$@"; then return 1; fi
    [ ! -e "$scratch/pulled" ] && [ ! -e "$scratch/args" ] || return 1
    grep -Fq 'complete restore credentials' "$scratch/log" || return 1
    for name in "$@"; do
      if grep -Fq "fixture $name" "$scratch/log"; then return 1; fi
    done
    return 0
  }

  It 'rejects a DP username with an admin password before pulling the backup'
    When call check_missing_pair DP_DB_USER MYSQL_ADMIN_PASSWORD
    The status should be success
  End
  It 'rejects an admin username with a DP password before pulling the backup'
    When call check_missing_pair MYSQL_ADMIN_USER DP_DB_PASSWORD
    The status should be success
  End
  It 'rejects an environment with no credentials before pulling the backup'
    When call check_missing_pair
    The status should be success
  End

  restore_command() {
    helm template test "${SHELLSPEC_CWD:?}/addons/mysql" --show-only templates/actionset-mydumper.yaml |
      ruby -ryaml -e 'puts YAML.safe_load(STDIN.read).fetch("spec").fetch("restore").fetch("postReady").first.fetch("job").fetch("command").first(2)'
  }
  It 'runs the embedded restore script with bash -c'
    When call restore_command
    The output should equal "$(printf 'bash\n-c')"
    The status should be success
  End
End
