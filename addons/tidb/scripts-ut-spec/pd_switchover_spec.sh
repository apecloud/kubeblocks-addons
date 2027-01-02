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
    PD_POD_FQDN_LIST="pd-0.peer,pd-1.peer,pd-2.peer"
    member_list='[{"name":"pd-0"},{"name":"pd-1"},{"name":"pd-2"}]'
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
                echo "$*" >> "$query"
                if [[ -n ${query_error:-} ]]; then
                    echo "$query_error"
                    return "${query_status:-0}"
                fi
                if [[ -s $actions ]]; then
                    current=${after_action-$current}
                fi
                printf '{"leader":{"name":"%s"},"members":%s}\n' "$current" "$member_list"
                ;;
            *" member leader transfer "*|*" member leader resign")
                echo "$*" >> "$actions"
                if [[ "$*" == *" member leader transfer ${unreachable:-}" ]]; then
                    action_error="MoveLeader timed out"
                fi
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
        PD_POD_FQDN_LIST="pd-2.peer,pd-1.peer"
        KB_ENABLE_TLS_BETWEEN_COMPONENTS=true
        tls="-u https://127.0.0.1:2379 --cacert /etc/pki/cluster-tls/ca.pem --cert /etc/pki/cluster-tls/cert.pem --key /etc/pki/cluster-tls/key.pem"
        When call run_pd_switchover
        The status should be success
        The contents of file "$query" should equal "$tls member"
        The contents of file "$actions" should include "$tls member leader transfer pd-1"
    End

    It "indexes only registered retained pods by seed in FQDN order"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        PD_POD_FQDN_LIST="pd-3.peer,,pd-2.peer,pd-1.peer"
        When call read_pd_leader 3
        The status should be success
        The output should equal $'pd-0\tpd-1'
    End

    retry_scale_in() {
        # Unsetting RANDOM removes its special Bash behavior for this example.
        unset RANDOM SECONDS
        SECONDS=0
        RANDOM=0
        run_pd_switchover && return 1
        RANDOM=1
        run_pd_switchover
    }

    It "can switch to a healthy retained pod on a later call while pd-0 stays unreachable"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        unreachable=pd-0
        HOSTNAME=pd-3
        current=pd-3
        member_list='[{"name":"pd-0"},{"name":"pd-1"},{"name":"pd-2"},{"name":"pd-3"}]'
        When call retry_scale_in
        The status should be success
        The stderr should include "MoveLeader timed out"
        The contents of file "$actions" should include "member leader transfer pd-0"
        The contents of file "$actions" should include "member leader transfer pd-1"
    End

    It "transfers to the only registered retained pod on scale-in"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        PD_POD_FQDN_LIST="pd-3.peer,,pd-2.peer"
        When call run_pd_switchover
        The status should be success
        The contents of file "$query" should equal "-u http://127.0.0.1:2379 member"
        The contents of file "$actions" should equal "-u http://127.0.0.1:2379 member leader transfer pd-2"
        The variable KB_SWITCHOVER_CANDIDATE_NAME should equal ""
    End

    It "falls back to resign when no retained pod is registered"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        PD_POD_FQDN_LIST="pd-2.peer"
        member_list='[{"name":"pd-0"},{"name":"pd-20"}]'
        When call run_pd_switchover
        The status should be success
        The contents of file "$actions" should equal "-u http://127.0.0.1:2379 member leader resign"
    End

    It "waits after EOF without repeating automatic transfer during a persistent election gap"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        PD_POD_FQDN_LIST="pd-2.peer"
        action_error=EOF
        after_action=""
        unset SECONDS
        SECONDS=0
        When call run_pd_switchover
        The status should be failure
        The stderr should equal "PD transfer failed: rc=7 result=EOF leader=unknown"
        The contents of file "$actions" should equal "-u http://127.0.0.1:2379 member leader transfer pd-2"
        The variable SECONDS should equal 6
    End

    It "does not transfer or wait when scale-in starts without a leader"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        PD_POD_FQDN_LIST="pd-2.peer"
        current=""
        waited=false
        When call run_pd_switchover
        The status should be failure
        The stderr should equal "PD resign failed: rc=n/a result=<empty> leader=unknown"
        The contents of file "$actions" should be blank
        The variable waited should equal false
    End

    It "preserves the output of a failed member query"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        query_error="failed to initialize TLS"
        query_status=1
        When call run_pd_switchover
        The status should be failure
        The stderr should include "$query_error"
        The contents of file "$actions" should be blank
    End

    It "still resigns when retained and confirms the next leader after an election gap"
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
