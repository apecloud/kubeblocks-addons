# shellcheck shell=bash
# shellcheck disable=SC2034


# validate_shell_type_and_version defined in shellspec/spec_helper.sh used to validate the expected shell type and version this script needs to run.
# if ! validate_shell_type_and_version "bash" &>/dev/null; then
#   echo "mongodb replicaset_setup_spec.sh skip all cases because dependency bash is not installed."
#   exit 0
# fi

Describe "ProxySQL Entry Script Tests"

    init() {
        TEST_DATA_DIR="./test_data"
        export FRONTEND_TLS_ENABLED="false"
    }
    BeforeAll "init"

    cleanup() {
        rm -rf $TEST_DATA_DIR
    }
    AfterAll 'cleanup'

    Describe "Run proxysql-entry.sh with FRONTEND_TLS_ENABLED=false"
        It "runs successfully"
            replace_config_variables() {
                return 0
            }
            When run source ../scripts/proxysql-entry.sh
            The status should be failure
            The stdout should include "Configuring proxysql ..."
            The stderr should include "../scripts/proxysql-entry.sh"
        End
    End

    Describe "shutdown with unregistered children"
        Include ../scripts/proxysql-entry.sh

        It "ignores both an empty PID and zero"
            pid=0
            configure_pid=""
            kill() { echo "unexpected kill"; }
            wait() { echo "unexpected wait"; }
            When run shutdown 0
            The status should be success
            The output should equal ""
        End
    End

    Describe "ProxySQL process lifecycle"
        wait_until() {
            local attempt
            for ((attempt=0; attempt<100; attempt++)); do
                "$@" && return 0
                sleep 0.05
            done
            return 1
        }

        exited() { ! kill -0 "$1" 2>/dev/null; }

        run_lifecycle() (
            local scenario="$1" wrapper_pid="" child ready rc=0
            local fixture
            fixture=$(mktemp -d) || return 1
            export fixture
            cleanup_fixture() {
                # The old wrapper can strand either stub. Clean them up even on RED.
                if [[ "$wrapper_pid" =~ ^[1-9][0-9]*$ ]]; then
                    kill -KILL "$wrapper_pid" 2>/dev/null || :
                    wait "$wrapper_pid" 2>/dev/null || :
                fi
                for ready in "$fixture"/*.ready; do
                    [[ -s "$ready" ]] || continue
                    read -r child < "$ready"
                    if [[ "$child" =~ ^[1-9][0-9]*$ ]]; then
                        kill -KILL "$child" 2>/dev/null || :
                    fi
                done
                rm -rf "$fixture"
            }
            trap cleanup_fixture EXIT

            cat > "$fixture/proxysql" <<'STUB'
#!/usr/bin/env bash
name=${0##*/}
trap 'touch "$fixture/$name.term"; exit 0' TERM
echo "$$" > "$fixture/$name.ready"
while [[ ! -f "$fixture/$name.finish" ]]; do sleep 0.05; done
if [[ "$name" == configure ]]; then exit "$helper_status"; fi
exit 17
STUB
            chmod +x "$fixture/proxysql"
            ln -s proxysql "$fixture/configure"
            # Stub sed so the lifecycle test is independent of GNU/BSD in-place syntax.
            printf '#!/bin/sh\nexit 0\n' > "$fixture/sed"
            chmod +x "$fixture/sed"

            local helper_status=0
            if [[ "$scenario" == helper_failure ]]; then helper_status=23; fi
            export helper_status
            PATH="$fixture:$PATH" PROXYSQL_CONFIG_TPL=/dev/null \
                PROXYSQL_CONFIG_OUT="$fixture/proxysql.cnf" PROXYSQL_CONFIGURE_SCRIPT="$fixture/configure" \
                FRONTEND_TLS_ENABLED=false bash ../scripts/proxysql-entry.sh > "$fixture/log" 2>&1 &
            wrapper_pid=$!
            wait_until test -s "$fixture/proxysql.ready" && wait_until test -s "$fixture/configure.ready" || return 1

            case "$scenario" in
                during_configuration) kill -TERM "$wrapper_pid" ;;
                helper_failure) touch "$fixture/configure.finish" ;;
                after_configuration|proxy_exit)
                    touch "$fixture/configure.finish"
                    wait_until grep -q 'Waiting for proxysql' "$fixture/log" || return 1
                    if [[ "$scenario" == proxy_exit ]]; then
                        touch "$fixture/proxysql.finish"
                    else
                        kill -TERM "$wrapper_pid"
                    fi ;;
            esac
            wait_until exited "$wrapper_pid" || { echo 'wrapper did not exit'; return 1; }
            wait "$wrapper_pid" || rc=$?
            wrapper_pid=""

            for ready in "$fixture/proxysql.ready" "$fixture/configure.ready"; do
                read -r child < "$ready" && exited "$child" || { echo 'child still alive'; return 1; }
            done
            if [[ "$scenario" == during_configuration ]]; then
                [[ -f "$fixture/configure.term" ]] || return 1
            fi
            if [[ "$scenario" != proxy_exit ]]; then
                [[ -f "$fixture/proxysql.term" ]] || return 1
            fi
            echo "wrapper status $rc"
        )

        It "forwards TERM to both children during configuration and reaps them"
            When call run_lifecycle during_configuration
            The status should be success
            The output should equal "wrapper status 0"
        End

        It "stops and reaps ProxySQL when the helper fails and preserves the failure status"
            When call run_lifecycle helper_failure
            The status should be success
            The output should equal "wrapper status 23"
        End

        It "forwards TERM to ProxySQL after configuration and reaps it"
            When call run_lifecycle after_configuration
            The status should be success
            The output should equal "wrapper status 0"
        End

        It "returns the ProxySQL exit status after successful configuration"
            When call run_lifecycle proxy_exit
            The status should be success
            The output should equal "wrapper status 17"
        End
    End
End
