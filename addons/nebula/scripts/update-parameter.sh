#!/bin/sh
set -eu

if [ "$#" -eq 1 ] && [ -n "$1" ]; then
  echo "online parameter removal is not supported" >&2
  exit 112
fi
if [ "$#" -ne 2 ] || [ -z "$1" ]; then
  echo "usage: update-parameter.sh NAME VALUE; online parameter removal is not supported" >&2
  exit 112
fi

name="${1#--}"
value="$2"
case "${name}" in
  '' | *[!A-Za-z0-9_]*)
    echo "invalid parameter name" >&2
    exit 112
    ;;
esac
if (
  LC_ALL=C
  case "${value}" in
    *[[:cntrl:]]*) exit 0 ;;
  esac
  exit 1
); then
  echo "failed to update ${name}: value contains control characters" >&2
  exit 112
fi

if [ -z "${HTTP_PORT:-}" ]; then
  echo "failed to update ${name}: HTTP_PORT is not set" >&2
  exit 112
fi
case "${HTTP_PORT}" in
  0* | *[!0-9]*)
    echo "failed to update ${name}: invalid HTTP_PORT" >&2
    exit 112
    ;;
esac
if [ "${#HTTP_PORT}" -gt 5 ] || [ "${HTTP_PORT}" -gt 65535 ]; then
  echo "failed to update ${name}: invalid HTTP_PORT" >&2
  exit 112
fi

url="http://127.0.0.1:${HTTP_PORT}/flags"
escaped=$(LC_ALL=C printf '%s' "${value}" | LC_ALL=C sed 's/[\\"]/\\&/g')
body="{\"${name}\":\"${escaped}\"}"

if command -v curl >/dev/null 2>&1; then
  client=curl
elif command -v python3 >/dev/null 2>&1; then
  client=python3
else
  echo "neither curl nor python3 is available to update ${name}" >&2
  exit 112
fi

# Shell variables drop NUL. Map it to an invalid JSON byte first and carry
# the client status after the last newline so tr cannot mask a failure.
nl='
'
result=$(
  {
    rc=0
    if [ "${client}" = curl ]; then
      curl -q -s -m 10 --noproxy '*' -X PUT -H 'Content-Type: application/json' \
        -w '%{http_code}' -d "${body}" "${url}" 2>/dev/null || rc=$?
    else
      python3 -c '
import os, sys, urllib.error, urllib.request
try:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    req = urllib.request.Request(sys.argv[1], data=os.fsencode(sys.argv[2]), method="PUT", headers={"Content-Type": "application/json"})
    with opener.open(req, timeout=10) as rsp:
        sys.stdout.buffer.write(rsp.read() + ("%03d" % rsp.status).encode("ascii"))
except urllib.error.HTTPError as e:
    try:
        sys.stdout.write("%03d" % e.code)
    finally:
        e.close()
except BaseException as e:
    sys.stdout.write("ERR:%s" % type(e).__name__)
    sys.exit(1)
' "${url}" "${body}" 2>/dev/null || rc=$?
    fi
    printf '\n%d' "${rc}"
  } | LC_ALL=C tr '\000' '\001'
)
rc=${result##*"${nl}"}
res=${result%"${nl}"*}
if [ "${rc}" != 0 ]; then
  if [ "${client}" = curl ]; then
    echo "failed to update ${name}: curl exit code ${rc}" >&2
  else
    err_type="python3 execution failed"
    case "${res}" in
      ERR: | ERR:*[!A-Za-z0-9_]*) ;;
      ERR:*) err_type=${res#ERR:} ;;
    esac
    echo "failed to update ${name}: ${err_type}" >&2
  fi
  exit 1
fi

if [ "${#res}" -lt 3 ]; then
  echo "failed to update ${name}: unconfirmed HTTP status" >&2
  exit 1
fi
code=${res#"${res%???}"}
resp=${res%???}
case "${code}" in
  *[!0-9]* | 000)
    echo "failed to update ${name}: unconfirmed HTTP status" >&2
    exit 1
    ;;
  4??)
    echo "failed to update ${name}: request rejected, HTTP ${code}" >&2
    exit 112
    ;;
  2??)
    ;;
  *)
    echo "failed to update ${name}: unexpected HTTP ${code}" >&2
    exit 1
    ;;
esac

unconfirmed() {
  echo "failed to update ${name}: unconfirmed response, HTTP ${code}" >&2
  exit 1
}

# Check RFC 3629 before reducing strings to tokens. Leave an ASCII
# placeholder for each valid sequence so later passes cannot join fragments.
if [ -n "$(LC_ALL=C printf '%s' "${resp}" | LC_ALL=C tr -d '\001-\177')" ]; then
  b80=$(printf '\200'); b8f=$(printf '\217'); b90=$(printf '\220'); b9f=$(printf '\237')
  ba0=$(printf '\240'); bbf=$(printf '\277'); bc2=$(printf '\302'); bdf=$(printf '\337')
  be0=$(printf '\340'); be1=$(printf '\341'); bec=$(printf '\354'); bed=$(printf '\355')
  bee=$(printf '\356'); bef=$(printf '\357'); bf0=$(printf '\360'); bf1=$(printf '\361')
  bf3=$(printf '\363'); bf4=$(printf '\364')
  invalid_utf8=$(
    LC_ALL=C printf '%s\n' "${resp}" | LC_ALL=C sed "
      s/[${bc2}-${bdf}][${b80}-${bbf}]/./g
      s/${be0}[${ba0}-${bbf}][${b80}-${bbf}]/./g
      s/[${be1}-${bec}][${b80}-${bbf}][${b80}-${bbf}]/./g
      s/${bed}[${b80}-${b9f}][${b80}-${bbf}]/./g
      s/[${bee}-${bef}][${b80}-${bbf}][${b80}-${bbf}]/./g
      s/${bf0}[${b90}-${bbf}][${b80}-${bbf}][${b80}-${bbf}]/./g
      s/[${bf1}-${bf3}][${b80}-${bbf}][${b80}-${bbf}][${b80}-${bbf}]/./g
      s/${bf4}[${b80}-${b8f}][${b80}-${bbf}][${b80}-${bbf}]/./g
    " | LC_ALL=C tr -d '\001-\177'
  )
  if [ -n "${invalid_utf8}" ]; then
    unconfirmed
  fi
fi

# Escape the delimiters before marking quoted strings. Replace string
# values with %s but keep the original key distinctions until checked.
flat=$(
  LC_ALL=C printf '%s\n' "${resp}" | LC_ALL=C tr '\r' '\n' | LC_ALL=C sed '
    s/%/%p/g
    s/</%l/g
    s/>/%g/g
    s/\\\\/%e/g
    s/\\["\/bfnrt]/%e/g
    s/\\u[Dd][89ABab][0-9A-Fa-f][0-9A-Fa-f]\\u[Dd][CDEFcdef][0-9A-Fa-f][0-9A-Fa-f]/%e/g
    s/\\u[0-9A-CE-Fa-ce-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]/%e/g
    s/\\u[Dd][0-7][0-9A-Fa-f][0-9A-Fa-f]/%e/g
    s/"\([^"\\[:cntrl:]]*\)"/<\1>/g
  ' | LC_ALL=C tr '\n\t' '  ' | LC_ALL=C sed '
    s/<[^<>]*> *\([]},]\)/%s\1/g
  '
)

# Keys cannot contain literal newlines. Reject escaped or repeated keys.
seen="${nl}"
rest=${flat}
while :; do
  case "${rest}" in
    *'<'*'>'*)
      after=${rest#*'<'}
      key=${after%%'>'*}
      case "${key}" in
        *%e*) unconfirmed ;;
      esac
      case "${seen}" in
        *"${nl}${key}${nl}"*) unconfirmed ;;
      esac
      seen="${seen}${key}${nl}"
      rest=${after#*'>'}
      ;;
    *) break ;;
  esac
done

tokens=$(
  LC_ALL=C printf '%s\n' "${flat}" | LC_ALL=C sed '
    s/<errCode> *:/%k:/g
    s/<failedOptions> *:/%q:/g
    s/<[^<>]*> *:/%u:/g
    s/  */ /g
    s/ *\([][{},:]\) */\1/g
    s/^ //
    s/ $//
    s/\[%s\(,%s\)*\]/%a/g
    s/\([:[,]\)0\([]},]\)/\1%z\2/g
    s/\([:[,]\)-\{0,1\}[1-9][0-9]*\([]},]\)/\1%n\2/g
    s/\([:[,]\)true\([]},]\)/\1%b\2/g
    s/\([:[,]\)false\([]},]\)/\1%b\2/g
    s/\([:[,]\)null\([]},]\)/\1%b\2/g
  '
)

if [ "${tokens}" = "{%k:%z}" ]; then
  exit 0
fi

top=$(LC_ALL=C printf '%s\n' "${tokens}" | LC_ALL=C sed 's/^{\(%[kqu]:%[sznba]\(,%[kqu]:%[sznba]\)*\)}$/\1/')
if [ "${top}" != "${tokens}" ]; then
  members=",${top},"
  case "${members}" in
    *,%k:%[sba],* | *,%k:%z,* | *,%q:%[sznb],*) ;;
    *,%k:%n,* | *,%q:%a,*)
      echo "failed to update ${name}: request rejected, HTTP ${code}" >&2
      exit 112
      ;;
  esac
fi

unconfirmed
