#!/bin/bash
# Only the EXIT handler may emit diagnostics to KBAgent, even on shell errors.
exec 3>&2 >/dev/null 2>&1
set -eu
export LC_ALL=C
key=parameter
status=1
message='CONFIG SET outcome unknown'
tmpdir=''

finish() {
  if [[ -n $tmpdir ]]; then
    rm -rf -- "$tmpdir" 3>&- || true
  fi
  if (( status != 0 )); then
    printf '%s: %s\n' "$key" "$message" >&3
  fi
  exit "$status"
}
trap finish EXIT

# Only definite rejections allow Ops to roll back.
reject() {
  message=$1
  status=112
  exit "$status"
}

(( $# == 1 || $# == 2 )) || reject 'expected key and optional value'
case "$1" in
  'client-output-buffer-limit normal'|'client-output-buffer-limit replica'|'client-output-buffer-limit pubsub') ;;
  *) [[ $1 =~ ^[a-zA-Z][a-zA-Z0-9_.-]{0,127}$ ]] || reject 'invalid name' ;;
esac
key=$1
(( $# == 2 )) || reject 'online removal is unsupported'

name=${key%% *}
value=$2
if [[ $value == '""' ]]; then
  value=''
fi
if [[ $key != "$name" ]]; then
  value="${key#* } $value"
fi

if [[ -n ${REDIS_DEFAULT_PASSWORD:-} ]]; then
  export REDISCLI_AUTH="$REDIS_DEFAULT_PASSWORD"
else
  unset REDISCLI_AUTH
fi
read -r -a cli_args <<< "-e --raw ${REDIS_CLI_TLS_CMD:-}"
tmpdir=$(mktemp -d 3>&-)
rc=0
redis-cli "${cli_args[@]}" -p "${SERVICE_PORT:-6379}" CONFIG SET "$name" "$value" \
  3>&- >"$tmpdir/out" 2>"$tmpdir/err" || rc=$?

# With -e redis-cli writes protocol errors to stderr and exits 1.
# Other failures, including a nonzero exit with an OK reply, are ambiguous.
if (( rc == 0 )); then
  response=$tmpdir/out
elif (( rc == 1 )) && [[ ! -s $tmpdir/out ]]; then
  response=$tmpdir/err
else
  exit 1
fi

# Read through EOF to retain extra lines and reject embedded NULs.
if IFS= read -r -d '' reply <"$response"; then
  exit 1
fi
if [[ $reply == *$'\n' ]]; then
  reply=${reply%$'\n'}
  reply=${reply%$'\r'}
fi

# redis-cli can report failed AUTH before the server rejects CONFIG SET.
auth_rejection=$'^AUTH failed: WRONGPASS [^\r\n]+\r?\nNOAUTH Authentication required[.]$'
if (( rc == 0 )) && [[ $reply == OK ]]; then
  status=0
elif (( rc == 1 )) && [[ $reply =~ $auth_rejection ]]; then
  reject 'CONFIG SET rejected (NOAUTH)'
elif [[ $reply != *$'\n'* && $reply =~ ^(ERR|NOPERM|READONLY|WRONGPASS|NOAUTH|BUSY)([[:space:]]|$) ]]; then
  reject "CONFIG SET rejected (${BASH_REMATCH[1]})"
fi
