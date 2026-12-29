# shellcheck shell=bash
# shellcheck disable=SC2034,SC2317,SC2329,SC2288

Describe "PD switchover"
    TIDB_SCRIPTS_DIR="../scripts"
    __SOURCED__=true
    Include ../scripts/pd_switchover.sh

    HOSTNAME=pd-0
    KB_SWITCHOVER_ROLE=leader
    KB_SWITCHOVER_CANDIDATE_NAME=pd-1
    KB_ENABLE_TLS_BETWEEN_COMPONENTS=false
    current=pd-0
    query="${SHELLSPEC_TMPBASE}/pd-query"
    actions="${SHELLSPEC_TMPBASE}/pd-actions"
    reset_pd() {
        : > "$query"
        : > "$actions"
    }
    BeforeEach reset_pd

    /pd-ctl() {
        case "$*" in
            *" member")
                echo "$*" > "$query"
                if [[ -n ${query_error:-} ]]; then
                    echo "$query_error"
                    return 0
                fi
                if [[ -s $actions ]]; then
                    current=${after_action-$current}
                fi
                printf '{"leader":{"name":"%s"}}\n' "$current"
                ;;
            *" member leader transfer "*|*" member leader resign")
                echo "$*" >> "$actions"
                if [[ -n ${action_error:-} ]]; then
                    echo "$action_error" >&2
                    return 7
                fi
                echo "Success!"
                ;;
            *) return 99 ;;
        esac
    }

    sleep() {
        waited=true
        SECONDS=$((SECONDS + $1))
        if [[ -n ${after_wait:-} ]]; then
            after_action=$after_wait
        fi
    }

    It "skips TLS setup and PD calls on a follower"
        KB_SWITCHOVER_ROLE=follower
        TIDB_SCRIPTS_DIR=/missing
        When call run_pd_switchover
        The status should be success
        The output should include "nothing to do"
        The contents of file "$query" should be blank
        The contents of file "$actions" should be blank
    End

    It "skips transfer when the candidate is already leader"
        current=pd-1
        When call run_pd_switchover
        The status should be success
        The contents of file "$actions" should be blank
    End

    It "skips resign when another PD is already leader"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        current=pd-2
        When call run_pd_switchover
        The status should be success
        The contents of file "$actions" should be blank
    End

    It "queries and transfers to the candidate using TLS"
        KB_ENABLE_TLS_BETWEEN_COMPONENTS=true
        tls="-u https://127.0.0.1:2379 --cacert /etc/pki/cluster-tls/ca.pem --cert /etc/pki/cluster-tls/cert.pem --key /etc/pki/cluster-tls/key.pem"
        When call run_pd_switchover
        The status should be success
        The contents of file "$query" should equal "$tls member"
        The contents of file "$actions" should include "$tls member leader transfer pd-1"
    End

    It "resigns as local leader and confirms the next leader after an election gap"
        unset KB_SWITCHOVER_CANDIDATE_NAME
        action_error=EOF
        after_action=""
        after_wait=pd-2
        When call run_pd_switchover
        The status should be success
        The contents of file "$actions" should equal "-u http://127.0.0.1:2379 member leader resign"
    End

    It "accepts a transfer when the candidate becomes leader after a 503"
        action_error="[503] no leader"
        after_action=pd-1
        When call run_pd_switchover
        The status should be success
        The contents of file "$actions" should include "member leader transfer pd-1"
    End

    It "fails without waiting or resigning when the entry query fails"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        query_error="Failed to get pd members: tls: failed to verify certificate"
        waited=false
        When call run_pd_switchover
        The status should be failure
        The stderr should include "$query_error"
        The stderr should include "rc=n/a result=<empty> leader=unknown"
        The contents of file "$actions" should be blank
        The variable waited should equal false
    End

    It "reports the action error and latest leader on persistent failure"
        action_error="tls: private key does not match public key"
        after_action=pd-2
        When call run_pd_switchover
        The status should be failure
        The stderr should include "rc=7 result=$action_error leader=pd-2"
    End
End
