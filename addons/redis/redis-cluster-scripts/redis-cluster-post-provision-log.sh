#!/bin/bash

# Sourced by the postProvision action before running the manage script.
# Reserve a per-container ordinal atomically, including across interrupted calls.
post_provision_reserve_call() {
  local reservations=(/tmp/post-provision.call.*)
  local next=1
  if [[ -e ${reservations[0]} ]]; then
    next=$((${#reservations[@]} + 1))
  fi
  while ! (set -C; : > "/tmp/post-provision.call.$next") 2>/dev/null; do
    [[ -e /tmp/post-provision.call.$next ]] || { echo unknown; return; }
    next=$((next + 1))
  done
  echo "$next"
}

post_provision_lines() {
  local line in_key=false
  export TZ=UTC0
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == *'-----BEGIN '*'PRIVATE KEY-----'* ]]; then in_key=true; fi
    if [[ $in_key == true ]]; then
      if [[ $line == *'-----END '*'PRIVATE KEY-----'* ]]; then in_key=false; fi
      line='[REDACTED PRIVATE KEY]'
    elif [[ $line == *' -a '* || $line == *'ACL SETUSER '* || $line == 'user '* ]]; then
      line='[credential arguments omitted]'
    elif [[ -n ${REDIS_DEFAULT_PASSWORD:-} ]]; then
      line=${line//"$REDIS_DEFAULT_PASSWORD"/'[REDACTED]'}
    fi
    printf '%(%Y-%m-%dT%H:%M:%SZ)T pid=%s call=%s %s\n' -1 "$$" "$post_provision_call" "$line"
  done
}

post_provision_call=$(post_provision_reserve_call)
# Existing helpers toggle xtrace around commands. Expanded argv can contain
# credentials, so route xtrace away from both the artifact and captured stdout.
exec 9>/dev/null
BASH_XTRACEFD=9
exec > >(post_provision_lines) 2>&1
# Keep evidence separate from stdout used for command substitution in helpers.
exec 3>&1
printf 'postProvision begin\n' >&3
trap 'printf "postProvision end rc=%s\n" "$?" >&3' EXIT
