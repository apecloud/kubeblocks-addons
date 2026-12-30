#!/bin/sh
# Sourced by the replication reconfigure action, or invoked with one
# name=value file. A real parameter update must never toggle other variables.
set -u

# 2 invalid mode, 3 conflicting switch, 4 bad argument, 5 I/O failure.
apply_replication_mode_mapping() {
    param_file="${1:-}"
    if [ ! -f "$param_file" ] || [ ! -r "$param_file" ]; then
        echo "replication-mode-mapper: parameter file missing or unreadable" >&2
        return 4
    fi
    case "${MARIADB_REPLICATION_MODE:-}" in
        semisync) enabled=ON ;;
        async) enabled=OFF ;;
        "") enabled="" ;;
        *)
            echo "replication-mode-mapper: invalid replication mode" >&2
            return 2 ;;
    esac

    # Strip the synthetic key even without a configured mode. Stage all
    # changes so a conflict leaves the original parameter file untouched.
    mapped=$(mktemp "$param_file.mapped.XXXXXX") || return 5
    map_rc=0
    awk -v enabled="$enabled" '
        BEGIN {
            master = "rpl_semi_sync_master_enabled"
            slave = "rpl_semi_sync_slave_enabled"
            timeout = "rpl_semi_sync_master_timeout"
        }
        {
            eq = index($0, "=")
            key = tolower(substr($0, 1, eq - 1))
            gsub(/[[:space:]]/, "", key)
            if (key == "replicationmode") { synthetic = 1; next }
            if (enabled != "" && (key == master || key == slave)) {
                value = toupper(substr($0, eq + 1))
                if ((enabled == "ON" && value !~ /^(ON|1|TRUE)$/) ||
                    (enabled == "OFF" && value !~ /^(OFF|0|FALSE)$/)) {
                    conflict = key
                    exit
                }
            }
            seen[key] = 1
            print
        }
        END {
            if (conflict != "") {
                print "replication-mode-mapper: conflict with configured replication mode for " conflict > "/dev/stderr"
                exit 3
            }
            if (enabled != "" && (synthetic || NR == 0)) {
                if (!seen[master]) print master "=" enabled
                if (!seen[slave]) print slave "=" enabled
                if (!seen[timeout]) print timeout "=10000"
            }
        }
    ' "$param_file" > "$mapped" || map_rc=$?
    if [ "$map_rc" -ne 0 ]; then
        rm -f "$mapped"
        [ "$map_rc" -eq 3 ] && return 3
        return 5
    fi
    if cmp -s "$mapped" "$param_file"; then
        rm -f "$mapped" || return 5
    elif [ "$?" -ne 1 ] || ! mv "$mapped" "$param_file"; then
        rm -f "$mapped"
        return 5
    fi
}

${__SOURCED__:+false} : || return 0
apply_replication_mode_mapping "$@"
