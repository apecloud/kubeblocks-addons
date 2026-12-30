#!/bin/bash
set -eu
umask 077
state=/logs/.rotation

reopen() {
    case "$1" in
        general|error|slow) ;;
        *) return 64 ;;
    esac
    # Never flush the binary or relay logs.
    timeout 10 mysqladmin --no-defaults --protocol=tcp --host=127.0.0.1 \
        --port=3306 --user=kblogrotate --connect-timeout=3 flush-logs "$1" || return 1
    rm -f -- "$state/pending-$1"
}

rotate_once() {
    local stream
    # A previous postrotate may have failed or been interrupted after rename.
    for stream in general error slow; do
        if [[ -e "$state/pending-$stream" ]]; then
            reopen "$stream" || return 1
        fi
    done
    logrotate --state "$state/status" /rotation/logrotate.conf
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    return 0
fi

: "${MYSQL_PWD:?missing rotation credential}"
if [[ "${1:-}" == reopen ]]; then
    reopen "$2"
    exit 0
fi

mkdir -p "$state"
exec 9>"$state/lock"
flock -n 9
while true; do
    if rotate_once; then
        touch "$state/last-success"
        rm -f -- "$state/last-error"
    else
        touch "$state/last-error"
        echo "MySQL log rotation failed; check disk space, permissions and pending reopen markers" >&2
    fi
    sleep "${ROTATION_INTERVAL:?}"
done
