#!/bin/bash

set -eo pipefail

function getToolConfigValue() {
  awk -v key="$1" '
    {
      pos = index($0, "=")
      if (!pos) next
      name = substr($0, 1, pos - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      if (name != key) next
      value = substr($0, pos + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      print value
      exit
    }
  ' "$TOOL_CONFIG"
}

# shellcheck disable=SC2034
function setStorageVar() {
  TOOL_CONFIG=${TOOL_CONFIG:-/etc/datasafed/datasafed.conf}

  ACCESS_KEY_ID=$(getToolConfigValue access_key_id)
  SECRET_ACCESS_KEY=$(getToolConfigValue secret_access_key)
  ENDPOINT=$(getToolConfigValue endpoint)
  BUCKET=$(getToolConfigValue root)
  PROVIDER=$(getToolConfigValue provider)
  REGION=$(getToolConfigValue region)
  FORCE_PATH_STYLE=$(getToolConfigValue force_path_style)

  local has_force_path_style=false
  if grep -q '^[[:space:]]*force_path_style[[:space:]]*=' "$TOOL_CONFIG"; then
    has_force_path_style=true
  fi

  BR_EXTRA_ARGS=""
  S3_URL_OPTIONS=""
  if [[ "$PROVIDER" == "Alibaba" ]]; then
    ENDPOINT="https://${ENDPOINT}"
    BR_EXTRA_ARGS="--s3.provider alibaba"
  elif [[ "$PROVIDER" == "AWS" || "$PROVIDER" == "Minio" ||
          ( "$has_force_path_style" == true && ! "$PROVIDER" =~ ^(TencentCOS|HuaweiOBS|GCS)$ ) ]]; then
    if [[ -n "$REGION" ]]; then
      S3_URL_OPTIONS="&region=$REGION"
      if [[ -n "$ENDPOINT" ]]; then
        # Use the configured region instead of probing custom endpoints with HeadBucket.
        S3_URL_OPTIONS+="&provider=other"
      fi
    fi
    if [[ "$FORCE_PATH_STYLE" == [Ff][Aa][Ll][Ss][Ee] ||
          ( "$PROVIDER" == "AWS" && "$has_force_path_style" == false ) ]]; then
      S3_URL_OPTIONS+="&force-path-style=false"
    fi
  fi

  export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
  export DATASAFED_BACKEND_BASE_PATH=${DP_BACKUP_BASE_PATH}
}

function urlEncode() {
  local LC_ALL=C
  local i byte
  for ((i = 0; i < ${#1}; i++)); do
    byte=${1:i:1}
    case "$byte" in
      [A-Za-z0-9._~/=-]) printf '%s' "$byte" ;;
      *) printf '%%%02X' "'$byte" ;;
    esac
  done
}

function buildStorageURL() {
  local storage_path=$1
  printf 's3://%s%s?access-key=%s&secret-access-key=%s%s' \
    "$BUCKET" "$storage_path" "$(urlEncode "$ACCESS_KEY_ID")" "$(urlEncode "$SECRET_ACCESS_KEY")" "$S3_URL_OPTIONS"
}

function ensurePDAddress() {
  if [[ -n "${PD_ADDRESS:-}" ]]; then
    export PD_ADDRESS
    return 0
  fi

  local firstPD="${PD_POD_FQDN_LIST%%,*}"
  if [[ -n "$firstPD" ]]; then
    if [[ "$firstPD" == *:* ]]; then
      PD_ADDRESS="$firstPD"
    else
      PD_ADDRESS="$firstPD:2379"
    fi
    export PD_ADDRESS
    echo "PD_ADDRESS is empty; derived PD_ADDRESS=$PD_ADDRESS from PD_POD_FQDN_LIST"
    return 0
  fi

  echo "PD_ADDRESS is required but empty; set PD_ADDRESS or PD_POD_FQDN_LIST" >&2
  return 1
}

# Save backup status info file for syncing progress.
# timeFormat: %Y-%m-%dT%H:%M:%SZ
function DP_save_backup_status_info() {
  local totalSize=$1
  local startTime=$2
  local stopTime=$3
  local timeZone=$4
  local extras=$5
  local timeZoneStr=""
  if [ -n "${timeZone}" ]; then
    timeZoneStr=$(printf ',"timeZone":"%s"' "${timeZone}")
  fi
  if [ -z "${stopTime}" ]; then
    printf '{"totalSize":"%s"}' "${totalSize}" > "${DP_BACKUP_INFO_FILE}"
  elif [ -z "${startTime}" ]; then
    printf '{"totalSize":"%s","extras":[%s],"timeRange":{"end":"%s"%s}}' "${totalSize}" "${extras}" "${stopTime}" "${timeZoneStr}" > "${DP_BACKUP_INFO_FILE}"
  else
    printf '{"totalSize":"%s","extras":[%s],"timeRange":{"start":"%s","end":"%s"%s}}' "${totalSize}" "${extras}" "${startTime}" "${stopTime}" "${timeZoneStr}" > "${DP_BACKUP_INFO_FILE}"
  fi
}
