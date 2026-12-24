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

    It "transfers immediately without reading or sleeping"
        mock_pd 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$transfer"
    End

    It "resigns immediately without reading or sleeping"
        unset KB_SWITCHOVER_CANDIDATE_NAME
        mock_pd 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$resign"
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
            mock_pd "$1" "$target"
            When call run_pd_switchover
            The status should be success
            The contents of file "$calls" should equal "$transfer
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
            mock_pd '[503] no leader' "$1" sleep "$third"
            When call run_pd_switchover
            The status should be success
            The contents of file "$calls" should equal "$resign
$member
sleep 1
$member"
        End
    End

    It "waits out a leaderless window before repeating a transfer"
        mock_pd '[503] no leader' '{}' sleep "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$transfer
$member
sleep 1
$member"
    End

    It "fails resign when no valid leader appears"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd 'EOF' '{}' sleep '{}' 'redirect' '{}' sleep '{}' '[503] no leader' '{}'
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=0 result=[503] no leader leader=unknown"
        The contents of file "$calls" should equal "$resign
$member
sleep 1
$member
$resign
$member
sleep 1
$member
$resign
$member"
    End

    It "retries resign while the local PD is still leader"
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd 'error:EOF' "$local_pd" sleep "$local_pd" '[500] redirect' "$third"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$resign
$member
sleep 1
$member
$resign
$member"
    End

    It "retries transfer for a third leader and the old leader"
        mock_pd 'error:EOF' "$third" sleep "$local_pd" 'Success!'
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$transfer
$member
sleep 1
$member
$transfer"
    End

    It "stops on a permanent transfer error after checking the leader"
        mock_pd 'Failed to transfer: no valid pd' "$third"
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=0 result=Failed to transfer: no valid pd leader=pd-2"
        The contents of file "$calls" should equal "$transfer
$member"
    End

    It "stops after three actions and retains the last stderr and exit code"
        mock_pd 'EOF' "$third" sleep "$third" 'redirect' "$third" sleep "$third" 'error:connection reset' "$third"
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=7 result=connection reset leader=pd-2"
        The contents of file "$calls" should equal "$transfer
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

    It "stops scheduling calls at the time limit without logging credentials"
        elapsed=15
        KB_SWITCHOVER_CANDIDATE_NAME=""
        mock_pd 'error:EOF password=secret' 'error:token=secret'
        When call run_pd_switchover
        The status should equal 1
        The stderr should include "rc=7 result=[redacted] leader=unknown"
        The stderr should not include "secret"
        The contents of file "$calls" should equal "$resign
$member
sleep 1"
    End

    It "passes TLS arguments to both the action and the confirmation"
        KB_ENABLE_TLS_BETWEEN_COMPONENTS=true
        tls="-u|https://127.0.0.1:2379|--cacert|/etc/pki/cluster-tls/ca.pem|--cert|/etc/pki/cluster-tls/cert.pem|--key|/etc/pki/cluster-tls/key.pem|member"
        mock_pd 'error:EOF' "$target"
        When call run_pd_switchover
        The status should be success
        The contents of file "$calls" should equal "$tls|leader|transfer|pd-1
$tls"
    End
End
