# shellcheck shell=bash
# shellcheck disable=SC2034,SC2317,SC2329

Describe "pd member leave"
    TIDB_SCRIPTS_DIR="../scripts"
    __SOURCED__=true
    Include ../scripts/pd_memberleave.sh

    KB_LEAVE_MEMBER_POD_NAME="tidb-pd-1"
    KB_ENABLE_TLS_BETWEEN_COMPONENTS="false"
    PD_POD_FQDN_LIST="tidb-pd-0.peer,tidb-pd-1.peer,tidb-pd-2.peer"
    unset PD_ADDRESS
    PRESENT='{"members":[{"name":"tidb-pd-0"},{"name":"tidb-pd-1"},{"name":"tidb-pd-2"}],
              "leader":{"name":"tidb-pd-0"},"etcd_leader":{"name":"tidb-pd-2"}}'
    ABSENT='{"members":[{"name":"tidb-pd-0"}]}'

    mock_pd() {
        FIRST="$1"
        AFTER="$2"
        DELETE_OUTPUT="$3"
        DELETE_STATUS="${4:-0}"
        MEMBER_CALLS="${SHELLSPEC_TMPBASE}/member-calls"
        : > "$MEMBER_CALLS"

        pd_ctl() {
            local calls
            calls=$(wc -l < "$MEMBER_CALLS")
            printf '%s\n' "$*" >> "$MEMBER_CALLS"
            case "$*" in
                member)
                    if [ "$calls" -eq 0 ]; then
                        printf '%s\n' "$FIRST"
                    else
                        printf '%s\n' "$AFTER"
                    fi
                    ;;
                "member delete name $KB_LEAVE_MEMBER_POD_NAME")
                    printf '%s\n' "$DELETE_OUTPUT"
                    return "$DELETE_STATUS"
                    ;;
                *) return 99 ;;
            esac
        }
    }

    It "skips deletion when the member is already absent even without leaders"
        mock_pd "$ABSENT" "" ""
        When call run_pd_member_leave
        The status should be success
        The output should include "already absent"
        The contents of file "$MEMBER_CALLS" should equal "member"
    End

    It "deletes and verifies absence when different retained pods hold leadership"
        mock_pd "$PRESENT" "$ABSENT" "Success!"
        When call run_pd_member_leave
        The status should be success
        The output should include "member delete: Success!"
        The output should include "member leave success"
        The contents of file "$MEMBER_CALLS" should equal $'member\nmember delete name tidb-pd-1\nmember'
    End

    Describe "leader checks before deletion"
        Parameters
            'PD leader tidb-pd-1 is not retained' '.leader.name = "tidb-pd-1"'
            'PD leader tidb-pd-3 is not retained' '.leader.name = "tidb-pd-3"'
            'etcd leader tidb-pd-3 is not retained' '.etcd_leader.name = "tidb-pd-3"'
            'missing PD leader' 'del(.leader)'
            'missing etcd leader' 'del(.etcd_leader)'
            'missing PD leader' '.leader.name = ""'
            'missing etcd leader' '.etcd_leader.name = ""'
        End
        It "refuses deletion for $2"
            PD_POD_FQDN_LIST="tidb-pd-0.peer,,tidb-pd-1.peer,tidb-pd-2.peer,tidb-pd-30.peer"
            mock_pd "$(jq -c "$2" <<< "$PRESENT")" "" ""
            When call run_pd_member_leave
            The status should be failure
            The stderr should include "$1"
            The contents of file "$MEMBER_CALLS" should equal "member"
        End
    End

    It "reports a still-present member even if both leaders disappear after delete"
        mock_pd "$PRESENT" "$(jq 'del(.leader,.etcd_leader)' <<< "$PRESENT")" "Success!"
        When call run_pd_member_leave
        The status should be failure
        The output should include "member delete: Success!"
        The stderr should include "still present after delete"
    End

    It "succeeds after a 404 when the member is absent"
        mock_pd "$PRESENT" "$ABSENT" "Failed to delete member: [404] not found"
        When call run_pd_member_leave
        The status should be success
        The output should include "[404] not found"
        The output should include "member leave success"
    End

    It "fails after a redirect when the member is still present"
        mock_pd "$PRESENT" "$PRESENT" "[500] redirect to not leader"
        When call run_pd_member_leave
        The status should be failure
        The output should include "[500] redirect to not leader"
        The stderr should include "still present after delete"
    End

    It "fails even after Success! when the member is still present"
        mock_pd "$PRESENT" "$PRESENT" "Success!"
        When call run_pd_member_leave
        The status should be failure
        The output should include "member delete: Success!"
        The stderr should include "still present after delete"
    End

    It "skips deletion when the first read returns a non-JSON error"
        mock_pd "Failed to get pd members: dial tcp" "" ""
        When call run_pd_member_leave
        The status should be failure
        The stderr should include "unexpected pd-ctl member output: Failed to get pd members: dial tcp"
        The contents of file "$MEMBER_CALLS" should equal "member"
    End

    It "rejects a missing member list"
        mock_pd '{}' "" ""
        When call run_pd_member_leave
        The status should be failure
        The stderr should include 'unexpected pd-ctl member output: {}'
    End

    It "rejects an empty member list"
        mock_pd '{"members":[]}' "" ""
        When call run_pd_member_leave
        The status should be failure
        The stderr should include 'unexpected pd-ctl member output: {"members":[]}'
    End

    It "verifies absence even when delete exits nonzero"
        mock_pd "$PRESENT" "$ABSENT" "connection reset" 1
        When call run_pd_member_leave
        The status should be success
        The output should include "member delete: connection reset"
        The output should include "member leave success"
    End

    It "preserves stdout when the member command exits nonzero"
        pd_ctl() {
            echo "failed to initialize TLS"
            return 1
        }
        When call run_pd_member_leave
        The status should be failure
        The stderr should include "unexpected pd-ctl member output: failed to initialize TLS"
    End

    It "fails when the read after deletion returns invalid JSON"
        mock_pd "$PRESENT" "not JSON" "Success!"
        When call run_pd_member_leave
        The status should be failure
        The output should include "member delete: Success!"
        The stderr should include "unexpected pd-ctl member output: not JSON"
    End

    It "rejects an empty member name"
        KB_LEAVE_MEMBER_POD_NAME=""
        When call run_pd_member_leave
        The status should be failure
        The stderr should include "KB_LEAVE_MEMBER_POD_NAME is empty"
    End

    It "uses only remaining pods when PD_ADDRESS is unset"
        mock_pd "$ABSENT" "" ""
        When call run_pd_member_leave
        The status should be success
        The output should include "already absent"
        The variable PD_ENDPOINTS should equal "http://tidb-pd-0.peer:2379,http://tidb-pd-2.peer:2379"
    End

    It "keeps pd-10 when pd-1 leaves"
        PD_POD_FQDN_LIST="tidb-pd-1.peer,tidb-pd-10.peer"
        mock_pd "$ABSENT" "" ""
        When call run_pd_member_leave
        The status should be success
        The output should include "already absent"
        The variable PD_ENDPOINTS should equal "http://tidb-pd-10.peer:2379"
    End

    It "uses HTTPS and certificate arguments with TLS enabled"
        KB_ENABLE_TLS_BETWEEN_COMPONENTS="true"
        mock_pd "$ABSENT" "" ""
        When call run_pd_member_leave
        The status should be success
        The output should include "already absent"
        The variable PD_ENDPOINTS should equal "https://tidb-pd-0.peer:2379,https://tidb-pd-2.peer:2379"
        The variable extraArg should include "--cacert"
    End

    It "appends the service endpoint with its existing port"
        PD_ADDRESS="tidb-pd.default.svc:2379"
        mock_pd "$ABSENT" "" ""
        When call run_pd_member_leave
        The status should be success
        The output should include "already absent"
        The variable PD_ENDPOINTS should equal "http://tidb-pd-0.peer:2379,http://tidb-pd-2.peer:2379,http://tidb-pd.default.svc:2379"
    End

    It "fails when no endpoint remains"
        PD_POD_FQDN_LIST="tidb-pd-1.peer"
        When call run_pd_member_leave
        The status should be failure
        The stderr should include "no remaining PD endpoint"
    End
End
