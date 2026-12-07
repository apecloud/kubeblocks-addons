#!/bin/bash
set -e

pid=""
configure_pid=""
# The trap switches the next wait to a no-op. A TERM just before the wait
# therefore works as well as a TERM that interrupts a wait already in progress.
wait_action=wait

wait_for_child() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]] || return 1
    "$wait_action" "$1"
}

shutdown() {
    trap '' TERM INT
    local child
    local -a stopping=()
    for child in "$configure_pid" "$pid"; do
        if [[ "$child" =~ ^[1-9][0-9]*$ ]] && kill -TERM "$child" 2>/dev/null; then
            stopping+=("$child")
        fi
    done
    for child in "${stopping[@]}"; do
        wait "$child" || :
    done
    configure_pid=""
    pid=""
    exit "$1"
}

stop_if_requested() {
    if [[ "$wait_action" == : ]]; then
        shutdown 0
    fi
}

# This is magic for shellspec ut framework.
# Sometime, functions are defined in a single shell script.
# You will want to test it. but you do not want to run the script.
# When included from shellspec, __SOURCED__ variable defined and script
# end here. The script path is assigned to the __SOURCED__ variable.
${__SOURCED__:+false} : || return 0

# Record a signal even between a background spawn and capture of its PID.
trap 'wait_action=:' TERM INT

# use the current scrip name while putting log
script_name=${0##*/}

if [ "${FRONTEND_TLS_ENABLED}" == "true" ]; then
    cp /var/lib/frontend/server/ca.crt /var/lib/proxysql/proxysql-ca.pem
    cp /var/lib/frontend/server/tls.crt /var/lib/proxysql/proxysql-cert.pem
    cp /var/lib/frontend/server/tls.key /var/lib/proxysql/proxysql-key.pem
fi

# If command has arguments, prepend proxysql
if [ "${1:0:1}" = '-' ]; then
    CMDARG="$@"
fi

# if test by shellspec include, just return 0
if [ "${__SOURCED__:+x}" ]; then
  return 0
fi

# These paths are overridable so the signal-handling contract can be exercised
# end-to-end in tests. They default to the in-image paths (no behavior change).
: "${PROXYSQL_CONFIGURE_SCRIPT:=/scripts/proxysql/configure-proxysql.sh}"
: "${PROXYSQL_CONFIG_TPL:=/config/custom-config/proxysql.tpl}"
: "${PROXYSQL_CONFIG_OUT:=/proxysql.cnf}"

function replace_config_variables() {
  cat "${PROXYSQL_CONFIG_TPL}" > "${PROXYSQL_CONFIG_OUT}"
  sed -i "s|\${PROXYSQL_MONITOR_PASSWORD}|${PROXYSQL_MONITOR_PASSWORD}|g" "${PROXYSQL_CONFIG_OUT}"
  sed -i "s|\${PROXYSQL_CLUSTER_PASSWORD}|${PROXYSQL_CLUSTER_PASSWORD}|g" "${PROXYSQL_CONFIG_OUT}"
  sed -i "s|\${PROXYSQL_ADMIN_PASSWORD}|${PROXYSQL_ADMIN_PASSWORD}|g" "${PROXYSQL_CONFIG_OUT}"
}

echo "Configuring proxysql ..."
replace_config_variables

stop_if_requested
proxysql -c /proxysql.cnf -f $CMDARG &
pid=$!
stop_if_requested

"${PROXYSQL_CONFIGURE_SCRIPT}" &
configure_pid=$!
stop_if_requested

configure_rc=0
wait_for_child "$configure_pid" || configure_rc=$?
stop_if_requested
configure_pid=""
if (( configure_rc != 0 )); then
    shutdown "$configure_rc"
fi

echo "Waiting for proxysql ..."
proxysql_rc=0
wait_for_child "$pid" || proxysql_rc=$?
stop_if_requested
pid=""
exit "$proxysql_rc"
