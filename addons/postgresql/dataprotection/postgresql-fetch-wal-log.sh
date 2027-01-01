#!/bin/bash
# A segment may have been uploaded under a later date than its successors.
# Keep its repository path for pull, but order and deduplicate by basename.
function list_wal_archives() {
    local dirs dir files file name
    dirs=$(datasafed list /) || return 1
    for dir in $dirs; do
        [[ $dir == */ ]] || continue
        files=$(datasafed list "$dir") || return 1
        for file in $files; do
            [[ $file == *.zst ]] || continue
            name=${file##*/}
            name=${name%.zst}
            if [[ $name =~ ^[0-9A-F]{24}(\.partial)?$ || $name =~ ^[0-9A-F]{8}\.history$ ]]; then
                printf '%s\t%s\n' "$name" "$file"
            fi
        done
    done
}

function fetch-wal-log() (
    local wal_destination_dir=$1 start_wal_name=$2 restore_time pitr=$4
    restore_time=$(date -d "$3" +%s) || return 1
    DP_log "PITR: $pitr"

    # Sort on disk before the first pull. Do not use a partial index if
    # listing a later directory failed, even if an earlier WAL passed the target.
    local index
    mkdir -p "$wal_destination_dir" || return 1
    index=$(mktemp "$wal_destination_dir/.wal-index.XXXXXX") || return 1
    trap 'rm -f "$index"' EXIT
    if ! (
        set -f
        set -o pipefail
        list_wal_archives | LC_ALL=C sort -k1,1 -k2,2 > "$index" &&
            printf '%s\n' '__END__' >> "$index"
    ); then
        DP_error_log "failed to index WAL archive"
        return 1
    fi

    local wal_name file previous='' timeline completed_timeline='' latest_commit_time timestamp
    # A failed read looks like EOF, so require the marker even for an empty archive.
    local index_complete=0
    while IFS=$'\t' read -r -u 3 wal_name file; do
        if [[ $wal_name == "__END__" && -z $file ]]; then
            index_complete=1
            break
        fi
        [[ $wal_name != "$previous" ]] || continue
        previous=$wal_name
        timeline=${wal_name:0:8}
        if [[ $wal_name == *.history ]]; then
            # PostgreSQL needs the timeline ancestry regardless of the cutoff.
            [[ $pitr == true ]] || continue
        else
            [[ $wal_name < $start_wal_name ]] && continue
            [[ $pitr == true || $timeline == "${start_wal_name:0:8}" ]] || continue
            [[ $timeline != "$completed_timeline" ]] || continue
        fi

        DP_log "copying $wal_name"
        datasafed pull -d zstd "$file" "$wal_destination_dir/$wal_name" || return 1
        [[ $wal_name == *.history ]] && continue

        latest_commit_time=$(pg_waldump "$wal_destination_dir/$wal_name" --rmgr=Transaction 2>/dev/null | tail -n 1 | awk -F ' COMMIT ' '{print $2}' | awk -F ';' '{print $1}')
        [[ -n $latest_commit_time ]] || continue
        timestamp=$(date -d "$latest_commit_time" +%s) || return 1
        if [[ $timestamp -gt $restore_time ]]; then
            DP_log "exit when reaching the target time log."
            # The next timeline may still be required after a promotion.
            completed_timeline=$timeline
        fi
    done 3< "$index"
    if [[ $index_complete -ne 1 ]]; then
        DP_error_log "incomplete WAL archive index"
        return 1
    fi
    return 0
)
