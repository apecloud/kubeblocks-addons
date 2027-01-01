#!/bin/sh
set -e

do_reload() {
    if [ -z "${1:-}" ]; then
        echo "missing param name" >&2
        return 1
    fi
    case $# in
        1) statement='ALTER SYSTEM RESET :"name";' ;;
        2) statement="ALTER SYSTEM SET :\"name\" TO :'value';" ;;
        *) echo "expected a parameter name and optional value" >&2; return 1 ;;
    esac

    # psql expands quoted variables on stdin, not in a -c string.
    # Stop before reload on SQL errors and check the boolean reload result.
    if ! result=$(PGPASSWORD=$POSTGRES_PASSWORD psql -XqAt -h localhost -U "$POSTGRES_USER" \
        -v ON_ERROR_STOP=1 -v name="$1" -v value="${2-}" 2>/dev/null <<SQL
$statement
SELECT pg_reload_conf();
SQL
    ); then
        echo "PostgreSQL parameter update failed" >&2
        return 1
    fi
    if [ "$result" != t ]; then
        echo "pg_reload_conf failed" >&2
        return 1
    fi
}

[ -z "${__SOURCED__:-}" ] || return 0
do_reload "$@"
