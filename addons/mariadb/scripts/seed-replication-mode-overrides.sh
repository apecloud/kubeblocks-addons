#!/bin/sh
# Seed the installation mode before mariadbd starts. Use a separate layer
# so restarting never turns a user override into a mode default.
# Exit codes
# ----------
#
#   0 — success (seeded or no-op)
#   2 — invalid `MARIADB_REPLICATION_MODE` value
#   5 — IO failure during seed

set -u

SEED_REPLICATION_MODE_EXIT_OK=0
SEED_REPLICATION_MODE_EXIT_INVALID_MODE=2
SEED_REPLICATION_MODE_EXIT_IO=5

# Resolve the derived (master_enabled, slave_enabled) pair for a given
# mode. Stdout: two lines `master=<val>` and `slave=<val>`. Stderr +
# non-zero return on invalid mode.
seed_replication_mode_derive_master_slave() {
    mode="$1"
    case "${mode}" in
    async)
        printf "master=OFF\n"
        printf "slave=OFF\n"
        ;;
    semisync)
        printf "master=ON\n"
        printf "slave=ON\n"
        ;;
    *)
        echo "seed-replication-mode-overrides: invalid MARIADB_REPLICATION_MODE (expected async or semisync)" >&2
        return "${SEED_REPLICATION_MODE_EXIT_INVALID_MODE}"
        ;;
    esac
}

# Helper: write a single tmp file for the (name, value) pair into
# overrides_dir. Returns rc=5 on write failure (tmp cleaned up).
# Tmp filename pattern: `<param_name>.cnf.tmp.<pid>` colocated with
# the eventual target so the later mv is intra-filesystem atomic.
#
# Implementation note (Jack B5 smoke msg `6e6eab69`): uses a single
# `printf ... > tmp` simple command rather than `{ ... } > tmp`
# because bash compound-command redirection failures do NOT propagate
# to the surrounding `if !` test (see `bash -c 'if ! { echo ok; } >
# /no-such-dir/file; then echo X; fi'` — X never prints even though
# the redirect failed). A simple command's redirect failure does
# propagate, so we use printf and additionally post-check `[ -s ]`
# as a belt-and-suspenders guard against truncated writes.
seed_replication_mode_write_one_tmp() {
    overrides_dir="$1"
    param_name="$2"
    param_value="$3"

    target="${overrides_dir}/${param_name}.cnf"
    tmp="${target}.tmp.$$"

    if ! printf '[mysqld]\n%s = %s\n' "${param_name}" "${param_value}" > "${tmp}" 2>/dev/null; then
        rm -f "${tmp}" 2>/dev/null || true
        echo "seed-replication-mode-overrides: failed to write tmp override file for ${param_name}" >&2
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi
    if [ ! -s "${tmp}" ]; then
        rm -f "${tmp}" 2>/dev/null || true
        echo "seed-replication-mode-overrides: tmp override file for ${param_name} is empty after write (write was silently truncated)" >&2
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi
    return "${SEED_REPLICATION_MODE_EXIT_OK}"
}

# Helper: cleanup all 3 tmp files (used on any failure in the
# write-all-then-commit path). commit 16 dropped
# rpl_semi_sync_master_wait_for_slave_count (MariaDB unsupported).
seed_replication_mode_cleanup_all_tmps() {
    overrides_dir="$1"
    for name in rpl_semi_sync_master_enabled rpl_semi_sync_slave_enabled rpl_semi_sync_master_timeout; do
        rm -f "${overrides_dir}/${name}.cnf.tmp.$$" 2>/dev/null || true
    done
}

# Helper: verify that an existing target path is absent OR a regular
# file. If it exists but is a directory / symlink-to-dir / device /
# fifo / socket, refuse to write because `mv tmp target` would
# silently move tmp INTO a directory and leave the target unchanged
# in shape (Jack B4 fix msg `6e6eab69`).
seed_replication_mode_validate_target_type() {
    target="$1"
    if [ -e "${target}" ] && [ ! -f "${target}" ]; then
        echo "seed-replication-mode-overrides: target ${target} exists but is not a regular file (refusing to write — would not produce the expected override)" >&2
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi
    return "${SEED_REPLICATION_MODE_EXIT_OK}"
}

seed_replication_mode_read_existing_timeout() {
    target="$1"

    if [ ! -f "${target}" ]; then
        printf "10000\n"
        return "${SEED_REPLICATION_MODE_EXIT_OK}"
    fi

    value="$(awk -F= '
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*;/ { next }
        /^[[:space:]]*$/ { next }
        /^[[:space:]]*\[/ { next }
        {
          key=$1
          val=$2
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", key)
          gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
          if (key == "rpl_semi_sync_master_timeout") {
            print val
            exit
          }
        }
    ' "${target}")"

    case "${value}" in
    ''|*[!0-9]*)
        echo "seed-replication-mode-overrides: invalid existing rpl_semi_sync_master_timeout override" >&2
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
        ;;
    esac

    if [ "${value}" -gt 4294967295 ]; then
        echo "seed-replication-mode-overrides: existing rpl_semi_sync_master_timeout override is out of range" >&2
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi

    printf "%s\n" "${value}"
    return "${SEED_REPLICATION_MODE_EXIT_OK}"
}

# Main entry. Reads MARIADB_REPLICATION_MODE from env; returns 0 on
# success; returns 2 on invalid mode;
# returns 5 on IO failure.
#
# Multi-file commit pattern (Jack B5 fix msg `6e6eab69`): writes
# happen in 5 phases so a failure in any single file leaves the
# overrides dir in its prior state rather than partial / mixed.
#
#   Phase A — derive: compute all 3 (name, value) pairs into shell
#             vars. Fail-closed on invalid mode BEFORE any disk write.
#   Phase B — pre-validate target types: check each target is absent
#             OR a regular file (B4 backstop). Fail-closed without
#             touching disk.
#   Phase C — write 3 tmp files. If any tmp write fails, clean up all
#             3 tmp files (any subset that exists) and return rc=5.
#             At this point no target has been renamed yet, so the
#             on-disk overrides dir is unchanged from the prior run.
#   Phase D — byte-equal compare each tmp to its target; build the
#             rename list. Targets that are already byte-identical to
#             the staged content are skipped to preserve mtime.
#   Phase E — rename each entry in the rename list. Each rename is
#             intra-filesystem and atomic; the renames happen in tight
#             sequence to minimize the partial-commit window. If any
#             rename fails, the remaining tmp files are cleaned up
#             and rc=5 is returned (best-effort partial-state
#             reporting; previously-renamed targets are NOT rolled
#             back, but the failure exits the action loudly and the
#             container refuses to start mariadbd).
seed_replication_mode_overrides() {
    DATA_DIR="${MARIADB_DATADIR:-/var/lib/mysql}"
    overrides_dir="${MARIADB_MODE_OVERRIDES_DIR:-${MARIADB_RUNTIME_OVERRIDES_DIR:-${DATA_DIR}/mode-overrides.d}}"
    mode="${MARIADB_REPLICATION_MODE:-}"

    if [ ! -d "$overrides_dir" ] || [ ! -r "$overrides_dir" ] ||
       [ ! -w "$overrides_dir" ] || [ ! -x "$overrides_dir" ]; then
        echo "seed-replication-mode-overrides: overrides dir does not exist or is inaccessible" >&2
        return "$SEED_REPLICATION_MODE_EXIT_IO"
    fi
    if [ -z "$mode" ]; then
        rm -f "$overrides_dir"/rpl_semi_sync_*.cnf || return "$SEED_REPLICATION_MODE_EXIT_IO"
        return "$SEED_REPLICATION_MODE_EXIT_OK"
    fi

    # --- Phase A: derive ---
    pair_output="$(seed_replication_mode_derive_master_slave "${mode}")" || return $?
    master_value="$(printf '%s\n' "${pair_output}" | awk -F= '$1=="master"{print $2; exit}')" || return 5
    slave_value="$(printf '%s\n' "${pair_output}" | awk -F= '$1=="slave"{print $2; exit}')" || return 5
    timeout_value="$(seed_replication_mode_read_existing_timeout "${overrides_dir}/rpl_semi_sync_master_timeout.cnf")" || return $?

    # --- Phase B: pre-validate target types (B4) ---
    # alpha.89 v1 commit 16 (Helen 2026-05-20, live N=1 third
    # first-blocker fix): the previous 4-var list included the
    # MySQL-specific `rpl_semi_sync_master_wait_for_slave_count`
    # which MariaDB 11.4 does not recognize. Setting it in
    # runtime-overrides.d/ causes mariadbd to exit on first
    # startup with rc=7 "unknown variable". Removed. MariaDB
    # semisync waits for one slave; there is no equivalent
    # MariaDB variable.
    for name in rpl_semi_sync_master_enabled rpl_semi_sync_slave_enabled rpl_semi_sync_master_timeout; do
        if ! seed_replication_mode_validate_target_type "${overrides_dir}/${name}.cnf"; then
            return "${SEED_REPLICATION_MODE_EXIT_IO}"
        fi
    done

    # --- Phase C: write the 3 tmp files (commit 16 dropped
    # rpl_semi_sync_master_wait_for_slave_count, MariaDB-unsupported) ---
    if ! seed_replication_mode_write_one_tmp "${overrides_dir}" rpl_semi_sync_master_enabled "${master_value}"; then
        seed_replication_mode_cleanup_all_tmps "${overrides_dir}"
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi
    if ! seed_replication_mode_write_one_tmp "${overrides_dir}" rpl_semi_sync_slave_enabled "${slave_value}"; then
        seed_replication_mode_cleanup_all_tmps "${overrides_dir}"
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi
    if ! seed_replication_mode_write_one_tmp "${overrides_dir}" rpl_semi_sync_master_timeout "${timeout_value}"; then
        seed_replication_mode_cleanup_all_tmps "${overrides_dir}"
        return "${SEED_REPLICATION_MODE_EXIT_IO}"
    fi

    # --- Phase D & E: byte-equal compare + rename ---
    for name in rpl_semi_sync_master_enabled rpl_semi_sync_slave_enabled rpl_semi_sync_master_timeout; do
        target="${overrides_dir}/${name}.cnf"
        tmp="${target}.tmp.$$"
        if [ -f "$target" ]; then
            if cmp -s "$tmp" "$target"; then
                rm -f "$tmp" || return "$SEED_REPLICATION_MODE_EXIT_IO"
                continue
            elif [ "$?" -ne 1 ]; then
                seed_replication_mode_cleanup_all_tmps "$overrides_dir"
                return "$SEED_REPLICATION_MODE_EXIT_IO"
            fi
        fi
        if ! mv "${tmp}" "${target}"; then
            seed_replication_mode_cleanup_all_tmps "${overrides_dir}"
            echo "seed-replication-mode-overrides: failed to atomically rename tmp into place at ${target}; some prior renames in this batch may have already committed" >&2
            return "${SEED_REPLICATION_MODE_EXIT_IO}"
        fi
        # Post-rename sanity: target must now be a regular file. If
        # the rename succeeded into a directory shape we never want
        # to silently advertise success.
        if [ ! -f "${target}" ]; then
            seed_replication_mode_cleanup_all_tmps "${overrides_dir}"
            echo "seed-replication-mode-overrides: post-rename target ${target} is not a regular file (rename did not produce the expected override)" >&2
            return "${SEED_REPLICATION_MODE_EXIT_IO}"
        fi
    done

    return "${SEED_REPLICATION_MODE_EXIT_OK}"
}

# Standalone-invocation entry. When sourced (ShellSpec etc.),
# __SOURCED__ is set by the caller and we return without executing.
${__SOURCED__:+false} : || return 0

seed_replication_mode_overrides "$@"
exit $?
