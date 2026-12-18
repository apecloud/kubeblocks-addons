# shellcheck shell=bash
# ShellSpec calls hooks and mocks by name and reads the script's variables.
# shellcheck disable=SC2034,SC2329

if ! validate_shell_type_and_version "bash" 4 &>/dev/null; then
  echo "valkey_sync_acl_spec.sh skip all cases because dependency bash version 4 or higher is not installed."
  exit 0
fi

# shellcheck source=/dev/null
source ./utils.sh

common_library_file="./common.sh"
generate_common_library $common_library_file

Describe "Valkey Sync-ACL Bash Script Tests"
  Include $common_library_file
  Include ../scripts/sync-acl.sh

  init() {
    ut_mode="true"
    export SERVICE_PORT="6379"
  }
  BeforeAll "init"

  cleanup() {
    rm -f "${common_library_file}"
    unset SERVICE_PORT
  }
  AfterAll "cleanup"

  Describe "sync_acl_main()"
    setup_cluster() {
      unset VALKEY_DEFAULT_PASSWORD VALKEY_CLI_TLS_ARGS
      KB_JOIN_MEMBER_POD_NAME=vk-1
      KB_JOIN_MEMBER_POD_FQDN=vk-1.svc
      VALKEY_POD_FQDN_LIST="vk-1.svc,vk-2.svc,vk-0.svc"
      peer0_role=master
      peer2_role=slave
      join_role=slave
      app_flags='on >test-token ~* &* +@all'
      monitor_flags='on #test-hash ~* +@read'
      printf -v mock_list 'user default on nopass ~* &* +@all\r\n\r\nuser app %s\r\nuser monitor %s\r\n' \
        "$app_flags" "$monitor_flags"
      list_rc=0
      set_reply=OK
      set_rc=0
      save_reply=OK
      save_rc=0
      calls="${SHELLSPEC_TMPBASE}/sync-acl-calls"
      : > "$calls"
    }
    Before "setup_cluster"

    valkey-cli() {
      local host="$3" node_role
      shift 5  # --no-auth-warning -h HOST -p PORT
      case "$1 $2" in
        "INFO replication")
          echo "$host INFO replication" >> "$calls"
          case "$host" in
            vk-0.svc) node_role="$peer0_role" ;;
            vk-1.svc) node_role="$join_role" ;;
            vk-2.svc) node_role="$peer2_role" ;;
            vk-10.svc) node_role=master ;;
            *) return 1 ;;
          esac
          [ -n "$node_role" ] || return 1
          printf 'role:%s\r\n' "$node_role"
          ;;
        "ACL LIST")
          echo "$host ACL LIST" >> "$calls"
          printf '%s' "$mock_list"
          return "$list_rc"
          ;;
        "ACL SETUSER")
          # Verify the split arguments without writing rule payloads to the log.
          local reset_flag=""
          if [ "$4" = reset ]; then reset_flag=reset; fi
          echo "$host ACL SETUSER $3 $reset_flag" >> "$calls"
          case "$3" in
            app)
              [ "$#" -eq 9 ] && [ "${*:5}" = "$app_flags" ] || return 1
              printf 'OK\r\n' ;;
            monitor)
              [ "$#" -eq 8 ] && [ "${*:5}" = "$monitor_flags" ] || return 1
              printf '%s\r\n' "$set_reply"
              return "$set_rc" ;;
            *) return 1 ;;
          esac
          ;;
        "ACL SAVE")
          echo "$host ACL SAVE" >> "$calls"
          printf '%s\r\n' "$save_reply"
          return "$save_rc"
          ;;
        *) return 1 ;;
      esac
    }

    It "J1 rejects a missing join FQDN"
      KB_JOIN_MEMBER_POD_FQDN=""
      When call sync_acl_main
      The status should eq 1
      The stderr should include "KB_JOIN_MEMBER_POD_FQDN"
      The contents of file "$calls" should eq ""
    End

    It "J2 prefers the peer primary, resets each business user and saves once"
      When call sync_acl_main
      The status should be success
      The stdout should include "ACL sync complete"
      The contents of file "$calls" should include "vk-0.svc ACL LIST"
      The contents of file "$calls" should include "vk-1.svc ACL SETUSER app reset"
      The contents of file "$calls" should include "vk-1.svc ACL SETUSER monitor reset"
      The contents of file "$calls" should not include "SETUSER default"
      The value "$(grep -c 'vk-1.svc ACL SAVE' "$calls")" should eq 1
    End

    It "J2 skips the default user but still saves a default-only list"
      mock_list="user default on nopass ~* &* +@all"
      When call sync_acl_main
      The status should be success
      The stdout should include "ACL sync complete"
      The contents of file "$calls" should not include "SETUSER"
      The contents of file "$calls" should include "vk-1.svc ACL SAVE"
    End

    It "J2 derives the join name and keeps vk-10 as a source for vk-1"
      unset KB_JOIN_MEMBER_POD_NAME
      VALKEY_POD_FQDN_LIST="vk-1.svc,vk-10.svc"
      join_role=master
      When call sync_acl_main
      The status should be success
      The stdout should include "ACL sync complete"
      The contents of file "$calls" should include "vk-10.svc ACL LIST"
      The contents of file "$calls" should not include "vk-1.svc ACL LIST"
    End

    It "J3 stops at a connection failure without saving partially applied users"
      mock_list+=$'user later on nopass ~* +@read\r\n'
      set_reply="Could not connect to Valkey: Connection refused"
      set_rc=1
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ERROR: failed to set ACL for monitor: Could not connect"
      The contents of file "$calls" should include "SETUSER app reset"
      The contents of file "$calls" should not include "SETUSER later"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J3 rejects SETUSER with a nonzero exit even if the reply is OK"
      set_rc=1
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "failed to set ACL for monitor"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J4 rejects a NOAUTH reply even with a successful exit"
      set_reply="NOAUTH Authentication required"
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "failed to set ACL for monitor: NOAUTH"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J4 rejects an empty SETUSER reply"
      set_reply=""
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "failed to set ACL for monitor"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J5 validates the whole list before writing any users"
      mock_list+=$'NOAUTH Authentication required\r\n'
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ACL LIST"
      The stderr should not include "test-token"
      The stderr should not include "test-hash"
      The contents of file "$calls" should not include "SETUSER"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J5 rejects a failed LIST even if it returned user lines"
      list_rc=1
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ACL LIST"
      The stderr should not include "test-token"
      The contents of file "$calls" should not include "SETUSER"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J6 refuses a non-OK SAVE reply"
      save_reply="ERR not configured"
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ACL SAVE failed"
    End

    It "J6 refuses a nonzero SAVE exit even if the reply is OK"
      save_rc=1
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ACL SAVE failed"
    End

    It "J7 copies from the first reachable replica when the joining member became primary"
      join_role=master
      peer0_role=slave
      When call sync_acl_main
      The status should be success
      The stdout should include "ACL sync complete"
      The contents of file "$calls" should include "vk-2.svc ACL LIST"
      The contents of file "$calls" should include "vk-1.svc ACL SETUSER app reset"
      The contents of file "$calls" should include "vk-1.svc ACL SAVE"
    End

    It "J8 refuses an already promoted member with all peers unreachable"
      join_role=master
      peer0_role=""
      peer2_role=""
      When call sync_acl_main
      The status should eq 1
      The stderr should include "ACL source"
      The contents of file "$calls" should not include "ACL LIST"
    End

    It "J9 refuses to copy between replicas when no primary exists"
      peer0_role=slave
      When call sync_acl_main
      The status should eq 1
      The stderr should include "no primary"
      The contents of file "$calls" should not include "ACL LIST"
    End

    It "J10 skips a single-member cluster without contacting Valkey"
      VALKEY_POD_FQDN_LIST="$KB_JOIN_MEMBER_POD_FQDN"
      When call sync_acl_main
      The status should be success
      The stdout should include "single member — no ACL source to sync from"
      The contents of file "$calls" should eq ""
    End

    It "J11 repeats the same successful command sequence on replay"
      sync_twice() {
        local first
        sync_acl_main || return 1
        first=$(<"$calls")
        : > "$calls"
        sync_acl_main || return 1
        [ "$first" = "$(<"$calls")" ]
      }
      When call sync_twice
      The status should be success
      The stdout should include "ACL sync complete"
      The contents of file "$calls" should include "vk-1.svc ACL SETUSER app reset"
      The contents of file "$calls" should include "vk-1.svc ACL SAVE"
    End

    It "J12 keeps rule flags and password material out of logs"
      When call sync_acl_main
      The status should be success
      The stdout should not include ">"
      The stdout should not include "#test-hash"
      The stdout should not include "+@all"
      The stderr should eq ""
    End

    It "J12 redacts an ACL modifier echoed by a failed SETUSER"
      set_reply="ERR Error in ACL SETUSER modifier '#test-hash'"
      When call sync_acl_main
      The status should eq 1
      The stdout should not include "test-token"
      The stderr should include "failed to set ACL for monitor"
      The stderr should not include "test-hash"
      The contents of file "$calls" should not include "ACL SAVE"
    End

    It "J13 refuses an empty pod list without writing any users"
      VALKEY_POD_FQDN_LIST=""
      When call sync_acl_main
      The status should eq 1
      The stderr should include "VALKEY_POD_FQDN_LIST"
      The contents of file "$calls" should eq ""
    End

    It "J14 rejects an empty ACL LIST reply without saving"
      mock_list=""
      When call sync_acl_main
      The status should eq 1
      The stdout should include "Syncing ACL"
      The stderr should include "ACL LIST"
      The contents of file "$calls" should not include "SETUSER"
      The contents of file "$calls" should not include "ACL SAVE"
    End
  End
End
