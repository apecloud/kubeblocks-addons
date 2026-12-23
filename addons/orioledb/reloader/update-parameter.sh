#!/bin/sh

is_safe_param_name() {
    [ "${#1}" -le 128 ] || return 1
    case "$1" in
        [ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_]*) ;;
        *) return 1 ;;
    esac
    case "$1" in
        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*) return 1 ;;
    esac
}

emit_diag() {
    message="${safe_name:+$safe_name: }$1"
    case "$message" in
        *[![:print:]]*) message="${safe_name:+$safe_name: }unexpected internal error during parameter update" ;;
    esac
    diag_sent=1
    printf '%.199s\n' "$message" >&3
}

fail_reject() {
    exit_code=112
    emit_diag "$1"
    exit 112
}

fail_unknown() {
    exit_code=1
    emit_diag "$1"
    exit 1
}

on_exit() {
    trap - EXIT
    # Some shells report status zero on an unbound variable. Only trust explicit outcomes.
    if [ "$completed" -eq 0 ] && [ "$diag_sent" -eq 0 ]; then
        exit_code=1
        emit_diag 'unexpected internal error during parameter update'
    fi
    exit "$exit_code"
}

# Decode one complete guc-file.l string. Keep the original input for raw
# commands containing separate quoted fragments. Avoid losing trailing LFs.
unquote_pg_conf_literal() {
    UNQUOTED_VALUE=$1
    case "$1" in
        "'"*"'") rest=${1#\'}; rest=${rest%\'} ;;
        *) return 0 ;;
    esac
    decoded=''
    nul=0
    while [ -n "$rest" ]; do
        case "$rest" in
            "''"*) decoded="$decoded'"; rest=${rest#??} ;;
            "'"*) return 0 ;;
            \\*)
                rest=${rest#?}
                [ -n "$rest" ] || return 0
                ch=${rest%"${rest#?}"}
                rest=${rest#?}
                case "$ch" in
                    b) ch=$(printf '\b') ;;
                    f) ch=$(printf '\f') ;;
                    n) ch=$nl ;;
                    r) ch=$cr ;;
                    t) ch=$tab ;;
                    [0-7])
                        oct=$ch
                        while [ "${#oct}" -lt 3 ]; do
                            case "$rest" in
                                [0-7]*) oct=$oct${rest%"${rest#?}"}; rest=${rest#?} ;;
                                *) break ;;
                            esac
                        done
                        byte=$((0$oct & 255))
                        case "$byte" in
                            0) nul=1; ch='' ;;
                            10) ch=$nl ;;
                            *) ch=$(printf "\\$(printf '%03o' "$byte")") ;;
                        esac ;;
                esac
                decoded=$decoded$ch ;;
            *)
                chunk=${rest%%[\\\']*}
                decoded=$decoded$chunk
                rest=${rest#"$chunk"} ;;
        esac
    done
    [ "$nul" -eq 0 ] || return 1
    UNQUOTED_VALUE=$decoded
}

extract_sqlstate() {
    while IFS= read -r line; do
        line=${line%"$cr"}
        case "$line" in
            *':  '?????|*': '?????) code=${line##* } ;;
            *) continue ;;
        esac
        case "$code" in
            00*|01*|02*|*[!0-9A-Z]*) continue ;;
            ?????) printf '%s' "$code"; return 0 ;;
        esac
    done
}

run_psql() {
    PGPASSWORD="${POSTGRES_PASSWORD-}" PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-10}" \
        psql -w -XqAt -h "${PGHOST:-localhost}" -p "${PGPORT:-${POSTGRESQL_PORT_NUMBER:-5432}}" \
        -U "$POSTGRES_USER" -d "${PGDATABASE:-${POSTGRES_DB:-postgres}}" \
        -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate "$@" 3>&-
}

alter_system() {
    [ -n "${POSTGRES_USER-}" ] || fail_unknown 'missing PostgreSQL user configuration'
    rc=0
    errors=$(run_psql -v "name=$safe_name" "$@" 2>&1 >/dev/null <<SQL
$statement
SQL
    ) || rc=$?
    case "$rc" in
        0) return 0 ;;
        2) fail_unknown 'PostgreSQL connection failed during ALTER SYSTEM' ;;
        3)
            state=$(extract_sqlstate <<ERRORS
$errors
ERRORS
            )
            # 42501 can mean a filesystem error even after the atomic rename.
            case "$state" in
                22???|42601|42602|42704|42804|42939|55P02|0A000|25001|25006)
                    fail_reject "PostgreSQL rejected ALTER SYSTEM (SQLSTATE $state)" ;;
                ?????) fail_unknown "ALTER SYSTEM failed with uncertain state (SQLSTATE $state)" ;;
            esac ;;
    esac
    fail_unknown 'ALTER SYSTEM failed with unconfirmed PostgreSQL error'
}

reload_config() {
    # Protect trailing newlines from command substitution; accept exactly one row.
    result=$(
        run_psql 2>/dev/null <<'SQL' || exit 1
SELECT pg_reload_conf();
SQL
        printf .
    ) || fail_unknown 'ALTER SYSTEM committed; pg_reload_conf query failed'
    result=${result%.}
    result=${result%"$nl"}
    case "${result%"$cr"}" in
        t) return 0 ;;
        f) fail_unknown 'ALTER SYSTEM committed; pg_reload_conf returned false' ;;
        *) fail_unknown 'ALTER SYSTEM committed; invalid pg_reload_conf result' ;;
    esac
}

invalid_list() {
    fail_reject 'invalid list syntax for PostgreSQL parameter'
}

skip_spaces() {
    while :; do
        case "$rest" in
            ' '*|"$tab"*) rest=${rest#?} ;;
            *) break ;;
        esac
    done
}

# GUC_LIST_QUOTE needs one literal per item. Only placeholder names generated
# from the counter enter SQL; all data stays in positional psql arguments.
set_list() {
    rest=$value
    case "$rest" in *"$nl"*|*"$cr"*) invalid_list ;; esac
    skip_spaces
    if [ -z "$rest" ]; then
        if [ "$key" = search_path ] && [ -z "$value" ]; then
            statement="ALTER SYSTEM SET :\"name\" TO :'value';"
            alter_system -v value=
            return
        fi
        fail_reject 'empty list value is not supported via ALTER SYSTEM'
    fi

    set --
    count=0
    statement='ALTER SYSTEM SET :"name" TO '
    while :; do
        case "$rest" in
            '"'*)
                rest=${rest#?}
                item=''
                while :; do
                    chunk=${rest%%\"*}
                    item=$item$chunk
                    rest=${rest#"$chunk"}
                    case "$rest" in
                        '""'*) item=$item'"'; rest=${rest#??} ;;
                        '"'* ) rest=${rest#?}; break ;;
                        *) invalid_list ;;
                    esac
                done ;;
            *)
                item=${rest%%[,"$tab" \"]*}
                rest=${rest#"$item"}
                case "$key" in
                    search_path|temp_tablespaces)
                        item=$(printf '%s' "$item" | tr 'A-Z' 'a-z') ;;
                esac ;;
        esac
        [ -n "$item" ] || invalid_list
        count=$((count + 1))
        set -- "$@" -v "item_$count=$item"
        statement="$statement:'item_$count'"
        skip_spaces
        case "$rest" in
            '') break ;;
            ,*) rest=${rest#?}; skip_spaces; statement="$statement, " ;;
            *) invalid_list ;;
        esac
    done
    statement="$statement;"
    alter_system "$@"
}

update_parameter() (
    set -eu
    LC_ALL=C
    export LC_ALL
    exec 3>&2 2>/dev/null
    completed=0
    diag_sent=0
    exit_code=1
    safe_name=''
    trap on_exit EXIT

    [ -n "${1-}" ] || fail_reject 'missing parameter name'
    is_safe_param_name "$1" || fail_reject 'invalid parameter name'
    safe_name=$1
    [ "$#" -le 2 ] || fail_reject 'expected a parameter name and an optional value'
    nl='
'
    cr=$(printf '\r')
    tab=$(printf '\t')
    if [ "$#" -eq 1 ]; then
        statement='ALTER SYSTEM RESET :"name";'
        alter_system
    else
        unquote_pg_conf_literal "$2" || fail_reject 'invalid NUL escape in PostgreSQL parameter value'
        value=$UNQUOTED_VALUE
        key=$(printf '%s' "$safe_name" | tr 'A-Z' 'a-z')
        case "$key" in
            local_preload_libraries|output_plugin_libraries|search_path|session_preload_libraries|\
            shared_preload_libraries|temp_tablespaces|unix_socket_directories)
                set_list ;;
            *)
                statement="ALTER SYSTEM SET :\"name\" TO :'value';"
                alter_system -v "value=$value" ;;
        esac
    fi
    reload_config
    completed=1
    exit_code=0
)

do_reload() { update_parameter "$@"; }

if [ "${__SOURCED__:+x}" ]; then
    return 0 2>/dev/null || exit 0
fi
update_parameter "$@"
