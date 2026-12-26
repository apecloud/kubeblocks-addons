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
    local_pd='{"leader":{"name":"pd-0"}}'
    target='{"leader":{"name":"pd-1"}}'
    third='{"leader":{"name":"pd-2"}}'
    member="-u|http://127.0.0.1:2379|member"
    transfer="$member|leader|transfer|pd-1"
    resign="$member|leader|resign"
    calls="${SHELLSPEC_TMPBASE}/switchover-calls"

    mock_pd() {
        replies=("$@")
        : > "$calls"
    }

    /pd-ctl() {
        local index reply IFS='|'
        index=$(wc -l < "$calls")
        printf '%s\n' "$*" >> "$calls"
        reply=${replies[index]}
        case "$reply" in
            slow) command sleep 15; echo EOF; return 7 ;;
            error:*) echo "${reply#error:}" >&2; return 7 ;;
            failed:*) echo "${reply#failed:}"; return 1 ;;
            *) echo "$reply" ;;
        esac
    }

    sleep() {
        echo "sleep $1" >> "$calls"
        SECONDS=$((SECONDS + ${elapsed:-1}))
    }

    It "skips TLS setup and PD calls on a follower"
        KB_SWITCHOVER_ROLE=follower
        TIDB_SCRIPTS_DIR=/missing
        mock_pd
        When call run_pd_switchover
        The status should be success
        The output should include "nothing to do"
        The contents of file "$calls" should be blank
    End

    It "skips transfer when the candidate is already leader"
        mock_pd "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member"
    End

    It "skips resign when a different PD is already leader"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd "$third"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member"
    End

    It "allows a targeted transfer when the entry query fails"
        mock_pd 'error:EOF' 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer"
    End

    It "transfers after one entry check"
        mock_pd "$local_pd" 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer"
    End

    It "resigns after one entry check"
        unset KB_SWITCHOVER_CANDIDATE_NAME
        mock_pd "$local_pd" 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$resign"
    End

    Describe "transfer confirmation"
        Parameters
            '[503] no leader'
            '[500] redirect to not leader'
            'error:EOF'
            'failed:connection reset'
            'failed:Success!'
            'no valid pd'
        End
        It "confirms the candidate after $1"
            mock_pd "$local_pd" "$1" "$target"
            When call run_pd_switchover
            The status should be success
            The contents of file "$calls" should equal "$member
$transfer
$member"
        End
    End

    Describe "resign confirmation"
        Parameters
            '{"leader":{"name":null}}'
            '{"leader":{"name":""}}'
            '{"leader":{"name":123}}'
            '{}'
            'invalid JSON'
            'failed:{"leader":{"name":"pd-2"}}'
        End
        It "rechecks after $1 without resigning the new leader"
            KB_SWITCHOVER_CANDIDATE_NAME=""
            mock_pd "$local_pd" '[503] no leader' "$1" sleep "$third"
            When call run_pd_switchover
            The status should be success
            The contents of file "$calls" should equal "$member
$resign
$member
sleep 1
$member"
        End
    End

    It "waits out a leaderless window before repeating a transfer"
        mock_pd "$local_pd" '[503] no leader' '{}' sleep "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer
$member
sleep 1
$member"
    End

    It "never resigns when the leader remains unknown"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd '{}' sleep 'error:EOF' sleep '{"leader":{"name":""}}'
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=n/a result=<empty> leader=unknown"
        The contents of file "$calls" should equal "$member
sleep 1
$member
sleep 1
$member"
    End

    It "does not treat two empty names as proof of local leadership"
        HOSTNAME=""
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd '{}' sleep "$third"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
sleep 1
$member"
    End

    It "does not repeat resign when subsequent leader reads fail"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd "$local_pd" 'error:EOF' '{}' sleep 'error:EOF' sleep '{}'
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=7 result=EOF leader=unknown"
        The contents of file "$calls" should equal "$member
$resign
$member
sleep 1
$member
sleep 1
$member"
    End

    It "retries resign while the local PD is still leader"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd "$local_pd" 'error:EOF' "$local_pd" sleep "$local_pd" '[500] redirect' "$third"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$resign
$member
sleep 1
$member
$resign
$member"
    End

    It "retries transfer for a third leader and the old leader"
        mock_pd "$local_pd" 'error:EOF' "$third" sleep "$local_pd" 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer
$member
sleep 1
$member
$transfer"
    End

    It "stops on a permanent transfer error after checking the leader"
        mock_pd "$local_pd" 'Failed to transfer: no valid pd' "$third"
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=0 result=Failed to transfer: no valid pd leader=pd-2"
        The contents of file "$calls" should equal "$member
$transfer
$member"
    End

    It "stops after three actions and retains the last stderr and exit code"
        mock_pd "$local_pd" 'EOF' "$third" sleep "$third" 'redirect' "$third" sleep "$third" 'error:connection reset' "$third"
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=7 result=connection reset leader=pd-2"
        The contents of file "$calls" should equal "$member
$transfer
$member
sleep 1
$member
$transfer
$member
sleep 1
$member
$transfer
$member"
    End

    It "confirms the target even when the action crosses the deadline"
        mock_pd "$local_pd" slow "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer
$member"
    End

    It "confirms the target even when the wait crosses the deadline"
        elapsed=15
        mock_pd "$local_pd" 'error:EOF' '{}' sleep "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$member
$transfer
$member
sleep 1
$member"
    End

    It "reports the final leader and TLS error without retrying after the deadline"
        elapsed=15
        mock_pd "$local_pd" 'error:tls: private key does not match public key' '{}' sleep "$third"
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=7 result=tls: private key does not match public key leader=pd-2"
        The contents of file "$calls" should equal "$member
$transfer
$member
sleep 1
$member"
    End

    It "passes TLS arguments to both the action and the confirmation"
        KB_ENABLE_TLS_BETWEEN_COMPONENTS=true
        tls="-u|https://127.0.0.1:2379|--cacert|/etc/pki/cluster-tls/ca.pem|--cert|/etc/pki/cluster-tls/cert.pem|--key|/etc/pki/cluster-tls/key.pem|member"
        mock_pd "$local_pd" 'error:EOF' "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$tls
$tls|leader|transfer|pd-1
$tls"
    End
End
