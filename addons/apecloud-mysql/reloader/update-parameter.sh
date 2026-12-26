#!/bin/sh

update_parameter() (
    set -eu
    # Only sanitized diagnostics may reach the agent. Never pass FD 3 to mysql.
    exec 3>&2 2>/dev/null
    completed=0
    diag_sent=0
    exit_code=1
    validated_param=""

    emit_diag() {
        printf '%s%s\n' "${validated_param:+$validated_param: }" "$1" >&3
        diag_sent=1
    }

    fail_rejected() {
        emit_diag "$1"
        exit_code=112
        exit 112
    }

    fail_unknown() {
        emit_diag "$1"
        exit_code=1
        exit 1
    }

    on_exit() {
        if [ "$completed" -eq 1 ]; then return 0; fi
        if [ "$diag_sent" -eq 0 ]; then
            emit_diag "unexpected internal error during parameter update"
        fi
        exit "$exit_code"
    }
    trap on_exit EXIT
    export LC_ALL=C

    is_safe_param_name() {
        case "$1" in
            ''|[!A-Za-z_]*|*[!A-Za-z0-9_.-]*) return 1 ;;
        esac
        [ "${#1}" -le 128 ]
    }

    is_identifier() {
        case "$1" in
            ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) return 1 ;;
        esac
    }

    normalize_sql_var() {
        norm=$1
        while [ "${norm#*-}" != "$norm" ]; do
            norm="${norm%%-*}_${norm#*-}"
        done
        case "$norm" in
            loose_*) IS_LOOSE=1; SQL_NAME=${norm#loose_} ;;
            *) IS_LOOSE=0; SQL_NAME=$norm ;;
        esac
        case "$SQL_NAME" in
            *.*) is_identifier "${SQL_NAME%%.*}" && is_identifier "${SQL_NAME#*.}" ;;
            *) is_identifier "$SQL_NAME" ;;
        esac
    }

    mysql_exec() {
        mysql --user="${MYSQL_ROOT_USER:-}" --password="${MYSQL_ROOT_PASSWORD:-}" \
            --host=127.0.0.1 -P 3306 -NBe "$1" 3>&-
    }

    # Parse only the first error header. Client text may contain the input value.
    newline='
'
    cr=$(printf '\r')
    extract_mysql_error() {
        ERR_NUM=""
        ERR_LINE=""
        rest=$1
        while [ -n "$rest" ]; do
            line=${rest%%"$newline"*}
            case "$line" in
                "ERROR "[0-9]*)
                    ERR_LINE=${line%"$cr"}
                    code=${ERR_LINE#ERROR }
                    code=${code%% *}
                    case "$code" in
                        *[!0-9]*|???????*) return 0 ;;
                    esac
                    ERR_NUM=$code
                    return 0 ;;
            esac
            case "$rest" in
                *"$newline"*) rest=${rest#*"$newline"} ;;
                *) break ;;
            esac
        done
    }

    # Only known server rejections permit the controller to roll back automatically.
    is_rejection() {
        case "$ERR_NUM" in
            1064|1115|1193|1210|1221|1227|1228|1229|1230|1231|1232|1235|1238|\
            1273|1286|1289|1298|1366|1406|1621|1788|3111|3630) return 0 ;;
            *) return 1 ;;
        esac
    }

    check_sizing_mode() {
        if ! result=$(mysql_exec "SHOW GLOBAL VARIABLES WHERE Variable_name = 'innodb_dedicated_server';" 2>&1); then
            extract_mysql_error "$result"
            message="cannot determine InnoDB sizing mode${ERR_NUM:+ (ERROR $ERR_NUM)}"
            if is_rejection; then fail_rejected "$message"; fi
            fail_unknown "$message"
        fi
        # A successful client can still print a password warning before the row.
        while :; do
            case "$result" in
                'mysql: [Warning]'*"$newline"*) result=${result#*"$newline"} ;;
                'mysql: [Warning]'*) result="" ;;
                *) break ;;
            esac
        done
        case "$result" in
            ''|'innodb_dedicated_server	OFF'|'innodb_dedicated_server	0') ;;
            *) fail_rejected "cannot restore automatic InnoDB sizing online" ;;
        esac
    }

    is_decimal() {
        case "${1#-}" in
            ''|*[!0-9.]*|*.*.*|*.) return 1 ;;
            *) return 0 ;;
        esac
    }

    encode_bytes() {
        size=${1%[Bb]}
        case "$size" in
            *[Kk]) factor=1024;          max_safe=9007199254740991 ;;
            *[Mm]) factor=1048576;       max_safe=8796093022207 ;;
            *[Gg]) factor=1073741824;    max_safe=8589934591 ;;
            *[Tt]) factor=1099511627776; max_safe=8388607 ;;
            *) return 1 ;;
        esac
        num=${size%?}
        case "$num" in
            ''|*[!0-9]*) return 1 ;;
        esac
        num=${num#"${num%%[!0]*}"}
        num=${num:-0}
        # Do not even compare oversized integers with the shell's numeric test.
        if [ "${#num}" -lt "${#max_safe}" ] ||
            { [ "${#num}" -eq "${#max_safe}" ] && [ "$num" -le "$max_safe" ]; }; then
            SQL_VALUE=$((num * factor))
        else
            SQL_VALUE="$num * $factor"
        fi
    }

    quote_string() {
        sq="'"
        bs='\'
        value=$1
        # Keep the result in the shell so trailing newlines survive.
        for char in "$bs" "$sq"; do
            escaped=""
            while [ "${value#*"$char"}" != "$value" ]; do
                escaped="$escaped${value%%"$char"*}$char$char"
                value=${value#*"$char"}
            done
            value=$escaped$value
        done
        SQL_VALUE="'$value'"
    }

    if [ "$#" -eq 0 ] || [ -z "$1" ]; then
        fail_rejected "missing parameter name"
    fi
    if ! is_safe_param_name "$1" || ! normalize_sql_var "$1"; then
        fail_rejected "invalid parameter name"
    fi
    validated_param=$1
    if [ "$#" -gt 2 ]; then
        fail_rejected "expected a parameter name and an optional value"
    fi
    command -v mysql >/dev/null 2>&1 || fail_unknown "mysql client is not available"

    if [ "$#" -eq 1 ]; then
        case "$SQL_NAME" in
            innodb_buffer_pool_size|innodb_redo_log_capacity) check_sizing_mode ;;
        esac
        SQL_VALUE=DEFAULT
    elif is_decimal "$2"; then
        SQL_VALUE=$2
    else
        encode_bytes "$2" || quote_string "$2"
    fi

    if ! result=$(mysql_exec "SET GLOBAL $SQL_NAME = $SQL_VALUE;" 2>&1); then
        extract_mysql_error "$result"
        if [ "$ERR_NUM" = 1193 ] && { [ "$#" -eq 1 ] || [ "$IS_LOOSE" -eq 1 ]; }; then
            case "$ERR_LINE" in
                "ERROR 1193 ("*": Unknown system variable '$SQL_NAME'")
                    completed=1
                    exit 0 ;;
            esac
        fi
        if is_rejection; then
            fail_rejected "MySQL rejected parameter update (ERROR $ERR_NUM)"
        elif [ -n "$ERR_NUM" ]; then
            fail_unknown "MySQL parameter update failed (ERROR $ERR_NUM)"
        else
            fail_unknown "MySQL client execution failed"
        fi
    fi
    completed=1
)

if [ "${__SOURCED__:+x}" != "x" ]; then
    update_parameter "$@"
fi
