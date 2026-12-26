#!/bin/sh

is_safe_param_name() {
    case $1 in
        ''|[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*) return 1 ;;
    esac
    [ "${#1}" -le 128 ]
}

fail() {
    printf '%s%s\n' "$prefix" "$2" >&3
    diag_sent=1
    exit "$1"
}

on_exit() {
    # Bash 3.2 can report zero on a nounset error. Require explicit completion.
    if [ "$completed" = 0 ] && [ "$diag_sent" = 0 ]; then
        fail 1 'unexpected internal error during parameter update'
    fi
}

extract_sqlstate() {
    sqlstate=''
    while IFS= read -r line; do
        case $line in
            *':  '?????|*': '?????)
                code=${line##* }
                [ "${#code}" -eq 5 ] || continue
                case $code in
                    *[!0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ]*|00*|01*|02*) continue ;;
                esac
                sqlstate=$code
                return 0 ;;
        esac
    done
}

run_psql() {
    PGPASSWORD="${POSTGRES_PASSWORD-}" PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}" \
        psql -XqAt -h "${PGHOST:-localhost}" -p "${PGPORT:-${POSTGRESQL_PORT_NUMBER:-5432}}" \
        -U "$POSTGRES_USER" -d "${PGDATABASE:-${POSTGRES_DB:-postgres}}" \
        -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@"
}

apply_change() {
    [ -n "${POSTGRES_USER-}" ] || fail 1 'missing PostgreSQL user configuration'

    # Only definite pre-write errors permit rollback. Even 42501 can come
    # from syncing the directory after replacing postgresql.auto.conf.
    rc=0
    errors=$(run_psql -v "name=$name" "$@" 2>&1 >/dev/null 3>&- <<SQL
$statement
SQL
    ) || rc=$?
    case $rc in
        0) ;;
        2) fail 1 'PostgreSQL connection failed during ALTER SYSTEM' ;;
        3)
            extract_sqlstate <<EOF
$errors
EOF
            case $sqlstate in
                22???|42601|42602|42704|42804|42939|55P02|0A000|25001|25006)
                    fail 112 "PostgreSQL rejected ALTER SYSTEM (SQLSTATE $sqlstate)" ;;
                '') fail 1 'ALTER SYSTEM failed with unconfirmed PostgreSQL error' ;;
                *) fail 1 "ALTER SYSTEM failed with uncertain state (SQLSTATE $sqlstate)" ;;
            esac ;;
        *) fail 1 'ALTER SYSTEM failed with unconfirmed PostgreSQL error' ;;
    esac

    # The change is already on disk. Never request rollback on a reload error.
    # Protect trailing newlines from command substitution so an extra
    # blank row cannot turn a malformed response into a successful reload.
    answer=$(
        run_psql 2>/dev/null 3>&- <<'SQL' || exit 1
SELECT pg_reload_conf();
SQL
        printf .
    ) || fail 1 'ALTER SYSTEM committed; pg_reload_conf query failed'
    answer=${answer%.}
    answer=${answer%'
'}
    case ${answer%"$cr"} in
        t) completed=1 ;;
        f) fail 1 'ALTER SYSTEM committed; pg_reload_conf returned false' ;;
        *) fail 1 'ALTER SYSTEM committed; invalid pg_reload_conf result' ;;
    esac
}

invalid_list() {
    fail 112 'invalid list syntax for PostgreSQL parameter'
}

# Consume one SplitIdentifierString item, decoding doubled double quotes.
next_item() {
    rest=${rest#"${rest%%[![:blank:]]*}"}
    case $rest in
        \"*)
            rest=${rest#\"}
            item=''
            while :; do
                case $rest in *\"*) ;; *) invalid_list ;; esac
                item=$item${rest%%\"*}
                rest=${rest#*\"}
                case $rest in
                    \"*) item=$item'"'; rest=${rest#\"} ;;
                    *) break ;;
                esac
            done ;;
        *)
            item=${rest%%[,[:blank:]]*}
            rest=${rest#"$item"} ;;
    esac
    [ -n "$item" ] || invalid_list
    rest=${rest#"${rest%%[![:blank:]]*}"}
}

apply_list() {
    case $value in
        *'
'*|*"$cr"*) invalid_list ;;
        *[![:blank:]]*) ;;
        *)
            case $kind in
                reset) apply_change ;;
                required) fail 112 'empty list value is not supported via ALTER SYSTEM' ;;
                search)
                    [ -z "$value" ] || invalid_list
                    statement="ALTER SYSTEM SET :\"name\" TO :'value';"
                    apply_change -v 'value=' ;;
            esac
            return ;;
    esac

    # Generate only variable references in SQL. A single comma-containing
    # literal would make PostgreSQL quote the whole list as one library.
    rest=$value
    statement='ALTER SYSTEM SET :"name" TO '
    sep=''
    while :; do
        next_item
        var=item_$(($# / 2 + 1))
        set -- "$@" -v "$var=$item"
        statement="$statement$sep:'$var'"
        sep=', '
        case $rest in
            '') break ;;
            ,*) rest=${rest#,} ;;
            *) invalid_list ;;
        esac
    done
    statement="$statement;"
    apply_change "$@"
}

update_parameter() (
    set -eu
    exec 3>&2 2>/dev/null
    completed=0 diag_sent=0 prefix=''
    trap on_exit EXIT
    export LC_ALL=C
    cr=$(printf '\r')

    [ -n "${1-}" ] || fail 112 'missing parameter name'
    is_safe_param_name "$1" || fail 112 'invalid parameter name'
    name=$1
    prefix="$name: "
    statement='ALTER SYSTEM RESET :"name";'
    case $# in
        1) apply_change; return ;;
        2) value=$2 ;;
        *) fail 112 'expected a parameter name and an optional value' ;;
    esac

    # Properties templates may include the surrounding single quotes.
    case $value in
        \'*\') value=${value#\'}; value=${value%\'} ;;
    esac

    # GUC_LIST_QUOTE parameters, grouped by their empty-list behavior.
    case $name in
        [Ss][Ee][Aa][Rr][Cc][Hh]_[Pp][Aa][Tt][Hh]) kind=search ;;
        [Ss][Hh][Aa][Rr][Ee][Dd]_[Pp][Rr][Ee][Ll][Oo][Aa][Dd]_[Ll][Ii][Bb][Rr][Aa][Rr][Ii][Ee][Ss]|\
        [Uu][Nn][Ii][Xx]_[Ss][Oo][Cc][Kk][Ee][Tt]_[Dd][Ii][Rr][Ee][Cc][Tt][Oo][Rr][Ii][Ee][Ss]) kind=required ;;
        [Ll][Oo][Cc][Aa][Ll]_[Pp][Rr][Ee][Ll][Oo][Aa][Dd]_[Ll][Ii][Bb][Rr][Aa][Rr][Ii][Ee][Ss]|\
        [Oo][Uu][Tt][Pp][Uu][Tt]_[Pp][Ll][Uu][Gg][Ii][Nn]_[Ll][Ii][Bb][Rr][Aa][Rr][Ii][Ee][Ss]|\
        [Ss][Ee][Ss][Ss][Ii][Oo][Nn]_[Pp][Rr][Ee][Ll][Oo][Aa][Dd]_[Ll][Ii][Bb][Rr][Aa][Rr][Ii][Ee][Ss]|\
        [Tt][Ee][Mm][Pp]_[Tt][Aa][Bb][Ll][Ee][Ss][Pp][Aa][Cc][Ee][Ss]) kind=reset ;;
        *)
            statement="ALTER SYSTEM SET :\"name\" TO :'value';"
            apply_change -v "value=$value"
            return ;;
    esac
    apply_list
)

do_reload() { update_parameter "$@"; }

if [ -z "${__SOURCED__-}" ]; then
    do_reload "$@"
fi
