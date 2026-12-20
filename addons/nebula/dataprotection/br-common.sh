#!/bin/bash

toolConfig=${DATASAFED_CONF:-/etc/datasafed/datasafed.conf}

conf_get() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$toolConfig" |
    sed -n '1s/[[:space:]]*$//p'
}

load_s3_config() {
  local endpoint region provider force_path_style port
  local no_port='^(https?)://(\[[^]]+\]|[^/:]+)(/.*)?$'
  bucket=$(conf_get root) || return 1
  access_key_id=$(conf_get access_key_id) || return 1
  secret_access_key=$(conf_get secret_access_key) || return 1
  endpoint=$(conf_get endpoint) || return 1
  region=$(conf_get region) || return 1
  S3_ARGS=(--s3.access_key "$access_key_id" --s3.secret_key "$secret_access_key")

  if [ -n "$endpoint" ]; then
    provider=$(conf_get provider) || return 1
    force_path_style=$(conf_get force_path_style) || return 1
    case "$provider" in
      [Mm][Ii][Nn][Ii][Oo]) force_path_style=true ;;
    esac
    # nebula-agent uses path-style addressing when the host includes a port.
    if [[ $force_path_style == true && $endpoint =~ $no_port ]]; then
      port=80
      if [ "${BASH_REMATCH[1]}" = https ]; then port=443; fi
      endpoint="${BASH_REMATCH[1]}://${BASH_REMATCH[2]}:$port${BASH_REMATCH[3]}"
    fi
    S3_ARGS+=(--s3.endpoint "$endpoint")
  fi
  if [ -n "$region" ]; then
    S3_ARGS+=(--s3.region "$region")
  fi
}

redact_br_output() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line//"$secret_access_key"/***}
    printf '%s\n' "${line//"$access_key_id"/***}"
  done
}

storage_uri() {
  printf 's3://%s/%s\n' "$bucket" "${DP_BACKUP_BASE_PATH#/}"
}

agent_up() {
  local host=$1
  [[ $host =~ ^[a-zA-Z0-9._-]+$ ]] || return 1
  timeout 3 bash -c "</dev/tcp/$host/8999" 2>/dev/null
}

csv_hosts() {
  printf '%s\n' "$1" | tr ',' '\n' | sed 's/:.*//; s/[[:space:]]//g; /^$/d'
}

metad_hosts() {
  csv_hosts "$NEBULA_METAD_SVC"
}
