# shellcheck shell=sh

Describe "dataprotection/pgdump-restore.sh"

  script_path() {
    printf "%s" "../dataprotection/pgdump-restore.sh"
  }

  setup() {
    tmpdir=$(mktemp -d -t pg-dump-restore-XXXXXX)
    bindir="${tmpdir}/bin"
    mkdir -p "${bindir}"
    PATH="${bindir}:${PATH}"
    CALL_LOG="${tmpdir}/calls.log"
    : > "${CALL_LOG}"
    rm -f /tmp/pg_restore.log
    DP_DATASAFED_BIN_PATH="${bindir}"
    DP_BACKUP_BASE_PATH="/backup"
    DP_BACKUP_NAME="backup-test"
    POSTGRES_PASSWORD="dp-secret"
    POSTGRES_USER="pguser"
    DP_DB_HOST="localhost"
    DP_DB_PORT="5432"
    BACKUP_DIR="${tmpdir}/restore-workdir"
    export PATH CALL_LOG DP_DATASAFED_BIN_PATH DP_BACKUP_BASE_PATH \
      DP_BACKUP_NAME POSTGRES_PASSWORD POSTGRES_USER DP_DB_HOST DP_DB_PORT BACKUP_DIR
    unset PG_RESTORE_EXIT PG_RESTORE_STDERR \
      jobs database databasePairs schemas tables schema_only conflict_policy 2>/dev/null || true
    write_stubs
  }

  cleanup() {
    rm -rf "${tmpdir}"
    rm -f /tmp/pg_restore.log
  }

  BeforeEach 'setup'
  AfterEach 'cleanup'

  write_stubs() {
    cat > "${bindir}/datasafed" <<'EOF'
#!/bin/sh
printf 'datasafed %s\n' "$*" >> "${CALL_LOG}"
if [ "$1" = "pull" ]; then
  printf '%s\n' "-- dump data"
fi
EOF
    cat > "${bindir}/tar" <<'EOF'
#!/bin/sh
printf 'tar %s\n' "$*" >> "${CALL_LOG}"
cat > /dev/null
EOF
    cat > "${bindir}/psql" <<'EOF'
#!/bin/sh
printf 'psql PGPASSWORD=%s args=%s\n' "${PGPASSWORD}" "$*" >> "${CALL_LOG}"
exit 0
EOF
    cat > "${bindir}/pg_restore" <<'EOF'
#!/bin/sh
printf 'pg_restore PGPASSWORD=%s args=%s\n' "${PGPASSWORD}" "$*" >> "${CALL_LOG}"
if [ -n "${PG_RESTORE_STDERR:-}" ]; then
  printf '%s\n' "${PG_RESTORE_STDERR}" >&2
fi
exit "${PG_RESTORE_EXIT:-0}"
EOF
    chmod +x "${bindir}/datasafed" "${bindir}/tar" "${bindir}/psql" "${bindir}/pg_restore"
  }

  call_log() {
    cat "${CALL_LOG}"
  }

  It "uses the PostgreSQL user and password for psql and pg_restore"
    export database="application"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "psql PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432"
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432"
  End

  It "restores into the mapped target database without -C"
    export database="application"
    export databasePairs="application:application_new"
    export schemas="myschema"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "psql PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -d postgres -Atc create database application_new"
    The result of function call_log should include "psql PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -d application_new -Atc create schema if not exists myschema"
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -j 4 -Fd -v -d application_new --no-owner --no-privileges -n myschema"
    The result of function call_log should not include " -n myschema -C"
  End

  It "creates selected table schemas in the mapped target database"
    export database="application"
    export databasePairs="application:application_new"
    export tables="myschema.items"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "psql PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -d application_new -Atc create schema if not exists myschema"
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -j 4 -Fd -v -d application_new --no-owner --no-privileges -t items --strict-names -n myschema"
    The result of function call_log should not include " -n myschema -C"
  End

  It "adds -C when the target database equals the source database"
    export database="application"
    export databasePairs="application:application"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -j 4 -Fd -v -d postgres --no-owner --no-privileges -C"
  End

  It "adds -C when no databasePairs entry matches the source database"
    export database="application"
    export databasePairs="other:other_new"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "psql PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -d postgres -Atc create database application"
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -j 4 -Fd -v -d postgres --no-owner --no-privileges -C"
    The result of function call_log should not include "create database other_new"
  End

  It "does not add -C for a renamed database under conflict_policy DROP"
    export database="application"
    export databasePairs="application:application_new"
    export conflict_policy="DROP"
    When run bash "$(script_path)"
    The status should eq 0
    The result of function call_log should include "pg_restore PGPASSWORD=dp-secret args=-h localhost -U pguser -p 5432 -j 4 -Fd -v -d application_new --no-owner --no-privileges --clean --if-exists"
    The result of function call_log should not include " --clean --if-exists -C"
  End

  It "fails on an invalid databasePairs entry"
    export database="application"
    export databasePairs="application"
    When run bash "$(script_path)"
    The status should be failure
    The error should include "invalid databasePairs entry 'application'"
    The result of function call_log should not include "pg_restore"
  End
End
