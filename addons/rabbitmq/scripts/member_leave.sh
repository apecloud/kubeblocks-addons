#!/bin/bash

LEAVE_BUDGET=${LEAVE_BUDGET:-25}

rmq_ctl() {
    local secs=$1 remaining=$((DEADLINE - SECONDS))
    shift
    (( remaining > 0 )) || return 1
    if (( remaining < secs )); then
        secs=$remaining
    fi
    # A child that outlives this script must not keep the lock held.
    timeout "$secs" rabbitmqctl "$@" 9>&-
}

acquire_lock() {
    command -v flock >/dev/null || return 0
    exec 9>/tmp/member_leave.lock || return 1
    flock -n 9
}

# RabbitMQ 3.8 uses ANSI-bold headings. Blank lines do not delimit sections.
# Require the next heading because EOF can hide a node even on CLI success.
cluster_status_section_nodes() {
    LC_ALL=C awk -v title="$1" '
        {
            gsub(/\033\[[0-?]*[ -\/]*[@-~]/, "")
            gsub(/\r/, "")
            sub(/[[:space:]]+$/, "")
        }
        !found { if ($0 == title) found = 1; next }
        /^$/ { next }
        !/^rabbit@/ { complete = 1; exit }
        /^rabbit@[^[:space:]:]+$/ { print }
        END { if (!complete) exit 1 }
    '
}

partitions_ok() {
    LC_ALL=C awk '
        {
            gsub(/\033\[[0-?]*[ -\/]*[@-~]/, "")
            gsub(/\r/, "")
            sub(/[[:space:]]+$/, "")
        }
        !found { if ($0 == "Network Partitions") found = 1; next }
        /^$/ { next }
        { ok = ($0 == "(none)"); exit }
        END { if (!ok) exit 1 }
    '
}

node_in() {
    local node
    while IFS= read -r node; do
        [[ $node == "$1" ]] && return 0
    done <<< "$2"
    return 1
}

# Keep this exact snapshot for classification. A failed or incomplete read
# must never count as evidence that the leaving node is absent.
read_status() {
    local limit=$1 node=${2:-$RABBITMQ_NODENAME}
    local target=()
    if [[ -n ${2:-} ]]; then
        target=(-n "$node")
    fi
    STATUS=$(rmq_ctl "$limit" "${target[@]}" cluster_status --formatter table) || return 1
    DISK=$(cluster_status_section_nodes 'Disk Nodes' <<< "$STATUS") || return 1
    RUNNING=$(cluster_status_section_nodes 'Running Nodes' <<< "$STATUS") || return 1
    [[ -n $DISK && -n $RUNNING ]] || return 1
    # Only L's discovery snapshot may omit the queried node from Running.
    [[ $node == "$L" ]] || node_in "$node" "$RUNNING"
}

probe_peer() {
    [[ $1 != "$L" && $1 != "$RABBITMQ_NODENAME" ]] || return 1
    read_status 5 "$1" || return 1
    Q=$1
}

choose_query_node() {
    local peer prefix n i
    if read_status 8; then
        if [[ $RABBITMQ_NODENAME != "$L" ]]; then
            Q=$RABBITMQ_NODENAME
            return 0
        fi
        # L may already be isolated. Only use its view to discover peers.
        while IFS= read -r peer; do
            probe_peer "$peer" && return 0
        done <<< "$RUNNING"
    fi

    # A stopped application cannot serve cluster_status. Try lower ordinals
    # and then n+1, including when the leaving pod has ordinal zero.
    [[ $KB_LEAVE_MEMBER_POD_NAME =~ ^(.+)-([0-9]+)$ ]] || return 1
    prefix=${BASH_REMATCH[1]}
    n=$((10#${BASH_REMATCH[2]}))
    for ((i = 0; i <= n + 1 && SECONDS < DEADLINE; i++)); do
        (( i == n )) && continue
        probe_peer "rabbit@$prefix-$i$SUF" && return 0
    done
    return 1
}

classify() {
    local node D=0 S=0
    if ! node_in "$L" "$DISK"; then
        echo Done
        return
    fi
    if [[ -z $RUNNING || $RUNNING == "$L" ]]; then
        echo NoPeer
        return
    fi

    # Count running disk survivors against the full, pre-removal membership.
    while IFS= read -r node; do
        (( D += 1 ))
        if [[ $node != "$L" ]] && node_in "$node" "$RUNNING"; then
            (( S += 1 ))
        fi
    done <<< "$DISK"
    if ! partitions_ok <<< "$STATUS" || ! (( (D >= 3 && 2*S > D) || (D == 2 && S >= 1) )); then
        echo Unsafe
    elif node_in "$L" "$RUNNING"; then
        echo StopApp
    else
        echo Forget
    fi
}

log_leave() {
    printf 'memberLeave L=%s Q=%s %s\n' "$L" "${Q:-unknown}" "$*"
}

main() {
    local tmp CUR SUF L Q state
    local DEADLINE=$((SECONDS + LEAVE_BUDGET))
    local STATUS DISK RUNNING
    if [[ -z ${KB_LEAVE_MEMBER_POD_NAME:-} || -z ${RABBITMQ_NODENAME:-} ]]; then
        echo 'memberLeave requires KB_LEAVE_MEMBER_POD_NAME and RABBITMQ_NODENAME'
        return 1
    fi
    tmp=${RABBITMQ_NODENAME#rabbit@}
    CUR=${tmp%%.*}
    SUF=${tmp#"$CUR"}
    L=rabbit@${KB_LEAVE_MEMBER_POD_NAME}${SUF}

    if ! acquire_lock; then
        log_leave 'cannot acquire lock'
        return 1
    fi
    if ! choose_query_node; then
        log_leave 'Unknown: no running peer with a readable cluster status'
        return 1
    fi

    state=$(classify) || return 1
    if [[ $state == StopApp ]]; then
        log_leave stop_app
        rmq_ctl 8 -n "$L" stop_app || log_leave 'stop_app failed, rechecking'
        if ! read_status 8 "$Q" || node_in "$L" "$RUNNING"; then
            log_leave 'Unknown: cannot confirm that the leaving node stopped'
            return 1
        fi
        # Another attempt may have finished, or the majority may have changed.
        state=$(classify) || return 1
    fi

    case "$state" in
        Done) log_leave Done; return 0 ;;
        Forget) log_leave forget_cluster_node ;;
        *) log_leave "$state"; return 1 ;;
    esac
    rmq_ctl 10 -n "$Q" forget_cluster_node "$L" || log_leave 'forget_cluster_node failed, rechecking'
    if ! read_status 8 "$Q" || node_in "$L" "$DISK"; then
        log_leave 'Unknown: removal unconfirmed, check quorum'
        return 1
    fi
    log_leave Done
}

if [[ -n ${__SOURCED__:-} ]]; then
    return 0
fi
main
