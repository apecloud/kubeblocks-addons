#!/bin/sh
# Reconcile the user layer against a single ConfigMap projection, after
# seeding mode defaults and before the first mariadbd process starts.
set -u

# Return "=value" for a present option (including "=" for an empty value),
# and nothing for an absent one. Preserve INI quoting on non-empty values.
reconcile_parse_configmap_value() {
    printf '%s\n' "$config_snapshot" | awk -v param="$1" '
        /^[[:space:]]*\[mysqld\]/ { in_mysqld = 1; next }
        /^[[:space:]]*\[/         { in_mysqld = 0; next }
        !in_mysqld || /^[[:space:]]*[#;]/ { next }
        {
            idx = index($0, "=")
            key = idx ? substr($0, 1, idx - 1) : $0
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
            gsub(/-/, "_", key)
            if (tolower(key) != param) next
            val = idx ? substr($0, idx + 1) : ""
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
            if (val == "\"\"" || val == "\047\047") val = ""
            last = "=" val
        }
        END { print last }
    '
}

# Check fences before any write, even when no override files exist yet.
validate_replication_fences() {
    read_only=$(reconcile_parse_configmap_value read_only) || return 1
    if [ -n "$read_only" ]; then
        echo "read_only: managed by replication role fencing" >&2
        return 1
    fi
    [ -n "$mode" ] || return 0
    for key in rpl_semi_sync_master_enabled rpl_semi_sync_slave_enabled; do
        option=$(reconcile_parse_configmap_value "$key") || return 1
        [ -n "$option" ] || continue
        case "$mode:${option#=}" in
            semisync:1|semisync:[Oo][Nn]|semisync:[Tt][Rr][Uu][Ee]) ;;
            async:0|async:[Oo][Ff][Ff]|async:[Ff][Aa][Ll][Ss][Ee]) ;;
            *)
                echo "$key: conflicts with configured replication mode" >&2
                return 1 ;;
        esac
    done
}

reconcile_one_override() {
    param="$1"
    target="$overrides_dir/$param.cnf"
    option=$(reconcile_parse_configmap_value "$param") || return 1
    if [ -z "$option" ]; then
        rm -f "$target"
        return $?
    fi

    tmp="$target.tmp.$$"
    if ! printf '[mysqld]\n%s = %s\n' "$param" "${option#=}" > "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    if [ -f "$target" ]; then
        if cmp -s "$tmp" "$target"; then
            rm -f "$tmp"
            return $?
        elif [ "$?" -ne 1 ]; then
            rm -f "$tmp"
            return 1
        fi
    fi
    if ! mv "$tmp" "$target"; then
        rm -f "$tmp"
        return 1
    fi
}

reconcile_runtime_overrides() {
    DATA_DIR="${MARIADB_DATADIR:-/var/lib/mysql}"
    overrides_dir="${MARIADB_RUNTIME_OVERRIDES_DIR:-${DATA_DIR}/runtime-overrides.d}"
    mode_dir="${MARIADB_MODE_OVERRIDES_DIR:-${DATA_DIR}/mode-overrides.d}"
    configmap="${MARIADB_CONFIGMAP_PATH:-/etc/mysql/conf.d/my.cnf}"
    mode="${MARIADB_REPLICATION_MODE:-}"
    case "$mode" in
        ""|async|semisync) ;;
        *) echo "Invalid configured replication mode" >&2; return 1 ;;
    esac

    if [ ! -d "$overrides_dir" ] || [ ! -r "$overrides_dir" ] ||
       [ ! -w "$overrides_dir" ] || [ ! -x "$overrides_dir" ]; then
        echo "Runtime overrides dir missing or inaccessible" >&2
        return 1
    fi
    if [ -e "$mode_dir" ] && { [ ! -d "$mode_dir" ] || [ ! -r "$mode_dir" ] || [ ! -x "$mode_dir" ]; }; then
        echo "Mode overrides dir inaccessible" >&2
        return 1
    fi
    # Without a projection, there is no deletion request to reconcile.
    [ -e "$configmap" ] || return 0
    if [ ! -f "$configmap" ] || [ ! -r "$configmap" ] || ! config_snapshot=$(cat "$configmap"); then
        echo "Cannot read MariaDB configuration" >&2
        return 1
    fi
    validate_replication_fences || return 1

    # Remove legacy user copies of managed switches even when my.cnf
    # contains the matching mode. Startup will set the role-specific pair.
    if [ -n "$mode" ]; then
        rm -f "$overrides_dir/rpl_semi_sync_master_enabled.cnf" \
              "$overrides_dir/rpl_semi_sync_slave_enabled.cnf" || return 1
    fi
    for file in "$overrides_dir"/*.cnf; do
        [ -e "$file" ] || continue
        if [ ! -f "$file" ] || [ ! -r "$file" ]; then
            echo "Invalid runtime override file" >&2
            return 1
        fi
        filename=${file##*/}
        reconcile_one_override "${filename%.cnf}" || return 1
    done

    # A mixed restart may have bypassed the Exec action. An explicit option
    # in my.cnf needs a user copy if a later mode include would mask it.
    for key in rpl_semi_sync_master_timeout rpl_semi_sync_master_enabled rpl_semi_sync_slave_enabled; do
        [ -z "$mode" ] || [ "$key" = rpl_semi_sync_master_timeout ] || continue
        [ -f "$mode_dir/$key.cnf" ] && [ ! -f "$overrides_dir/$key.cnf" ] || continue
        reconcile_one_override "$key" || return 1
    done
    return 0
}

${__SOURCED__:+false} : || return 0
reconcile_runtime_overrides "$@"
