#!/bin/bash
# sync-acl.sh — memberJoin action: sync ACL to the newly joined member.
#
# KubeBlocks injects:
#   KB_JOIN_MEMBER_POD_NAME  — name of the pod that just joined
#   KB_JOIN_MEMBER_POD_FQDN  — FQDN of the pod that just joined
#
# targetPodSelector: Any means this runs on any available pod. Prefer the
# current primary as the source. If the joining member was already promoted
# when the action is replayed, copy from a reachable replica instead.
#
# Why not rely on native replication?  Valkey replication transfers key-value
# data only; ACL rules are not replicated.  The ACL file (/data/users.acl) is
# a local file on each pod's PVC.  A brand-new replica starts with only the
# rules written by valkey-start.sh (i.e., the "default" user), so any custom
# accounts added later must be explicitly pushed over.

# shellcheck disable=SC2034
ut_mode="false"
test || __() {
  # when running in non-unit test mode, set the options "set -ex".
  set -ex;
}

set -e

port="${SERVICE_PORT:-6379}"

load_common_library() {
  # shellcheck source=/dev/null
  source /scripts/common.sh
}

build_cli() {
  local host="${1}"
  _cli=(valkey-cli --no-auth-warning -h "${host}" -p "${port}")
  if ! is_empty "${VALKEY_DEFAULT_PASSWORD}"; then
    _cli+=(-a "${VALKEY_DEFAULT_PASSWORD}")
  fi
  if ! is_empty "${VALKEY_CLI_TLS_ARGS}"; then
    # shellcheck disable=SC2206
    _cli+=(${VALKEY_CLI_TLS_ARGS})
  fi
}

get_replication_role() {
  local info
  build_cli "$1"
  info=$("${_cli[@]}" INFO replication 2>/dev/null) || return 1
  awk -F: '/^role:/ {print $2; exit}' <<< "${info//$'\r'/}"
}

# A successful empty result is reserved for a single-member cluster.
find_acl_source_fqdn() {
  local join_name="${KB_JOIN_MEMBER_POD_NAME:-${KB_JOIN_MEMBER_POD_FQDN%%.*}}"
  local fqdn first_replica="" peers=0
  local pod_fqdns=()
  if [ -z "${VALKEY_POD_FQDN_LIST}" ]; then
    echo "ERROR: VALKEY_POD_FQDN_LIST is empty." >&2
    return 1
  fi

  IFS=',' read -ra pod_fqdns <<< "${VALKEY_POD_FQDN_LIST}"
  for fqdn in "${pod_fqdns[@]}"; do
    [ -z "$fqdn" ] && continue
    [ "${fqdn%%.*}" = "$join_name" ] && continue
    peers=$((peers + 1))
    case "$(get_replication_role "$fqdn")" in
      master)
        echo "$fqdn"
        return 0 ;;
      slave)
        if [ -z "$first_replica" ]; then
          first_replica="$fqdn"
        fi ;;
    esac
  done

  if [ "$peers" -eq 0 ]; then
    return 0
  fi
  # accountProvision targets all members, so an existing replica can supply
  # the ACL when a switchover promoted the joining member before replay.
  if [ "$(get_replication_role "$KB_JOIN_MEMBER_POD_FQDN")" != master ]; then
    echo "ERROR: no primary found. Cannot determine an ACL source." >&2
    return 1
  fi
  if [ -z "$first_replica" ]; then
    echo "ERROR: no reachable replica available as an ACL source." >&2
    return 1
  fi
  echo "$first_replica"
}

sync_acl_to_replica() {
  local src_fqdn="$1" dst_fqdn="$2"
  local src_cli=() dst_cli=()
  build_cli "$src_fqdn"; src_cli=("${_cli[@]}")
  build_cli "$dst_fqdn"; dst_cli=("${_cli[@]}")
  echo "Syncing ACL from $src_fqdn → $dst_fqdn"

  # Validate the entire response before changing the target. A failed or mixed
  # reply can contain passwords, so never print the contents of ACL LIST.
  local acl_list rule
  local rules=()
  if ! acl_list=$("${src_cli[@]}" ACL LIST 2>&1); then
    echo "ERROR: could not read ACL LIST from $src_fqdn." >&2
    return 1
  fi
  while IFS= read -r rule; do
    [ -z "$rule" ] && continue
    if [[ "$rule" != "user "* ]]; then
      echo "ERROR: invalid ACL LIST response from $src_fqdn." >&2
      return 1
    fi
    rules+=("${rule#user }")
  done <<< "${acl_list//$'\r'/}"
  if [ "${#rules[@]}" -eq 0 ]; then
    echo "ERROR: ACL LIST from $src_fqdn returned no users." >&2
    return 1
  fi

  local username rule_flags out rc
  for rule in "${rules[@]}"; do
    username="${rule%% *}"
    # valkey-start.sh manages the default user locally.
    [ "$username" = default ] && continue
    rule_flags="${rule#* }"
    # Replace the previous rules (including rotated passwords) in one command.
    # Split the flags into arguments without expanding patterns such as ~*.
    set -f
    # shellcheck disable=SC2086
    if out=$("${dst_cli[@]}" ACL SETUSER "$username" reset ${rule_flags} 2>&1); then
      rc=0
    else
      rc=$?
    fi
    set +f
    out="${out//$'\r'/}"
    if [ "$rc" -ne 0 ] || [ "$out" != OK ]; then
      # Protocol errors may echo a rejected ACL modifier or a password.
      case "$out" in
        *"modifier "*|*"user "*|*">"*|*"#"*|*$'\n'*) out="[redacted]" ;;
      esac
      echo "ERROR: failed to set ACL for $username: $out" >&2
      return 1
    fi
  done

  # Never persist a partially applied list. valkey-cli can exit 0 on errors.
  if out=$("${dst_cli[@]}" ACL SAVE 2>&1); then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ "${out//$'\r'/}" != OK ]; then
    echo "ERROR: ACL SAVE failed on $dst_fqdn." >&2
    return 1
  fi
  echo "ACL sync complete."
}

sync_acl_main() {
  local src_fqdn
  if [ -z "${KB_JOIN_MEMBER_POD_FQDN}" ]; then
    echo "ERROR: KB_JOIN_MEMBER_POD_FQDN is not set." >&2
    return 1
  fi
  src_fqdn=$(find_acl_source_fqdn) || return 1
  if [ -z "$src_fqdn" ]; then
    echo "single member — no ACL source to sync from"
    return 0
  fi
  sync_acl_to_replica "$src_fqdn" "$KB_JOIN_MEMBER_POD_FQDN"
}

# This is magic for shellspec ut framework, do not modify!
${__SOURCED__:+false} : || return 0

load_common_library
sync_acl_main
