#!/bin/bash
set -eo pipefail

fail() { echo "$1" >&2; exit 1; }
csv_hosts() { printf '%s\n' "${1:-}" | tr ',' '\n' | sed 's/:.*//; s/[[:space:]]//g; /^$/d'; }

metad_agents_ready() {
  local host
  while IFS= read -r host; do
    timeout 3 bash -c '</dev/tcp/"$1"/8999' _ "$host" 2>/dev/null || { failed_metad=$host; return 1; }
  done <<< "$1"
}

kube_env_url() {
  [ -n "${CLUSTER_NAMESPACE:-}" ] || return 1
  local first="${1%%$'\n'*}" svc=""
  IFS=. read -r _ svc _ <<< "$first"
  [[ $svc == ?*-headless ]] || return 1
  printf 'https://kubernetes.default.svc/api/v1/namespaces/%s/configmaps/%s-env\n' "$CLUSTER_NAMESPACE" "${svc%-headless}"
}
kube() {
  local sa=${KUBE_SA_DIR:-/var/run/secrets/kubernetes.io/serviceaccount} token
  token=$(<"$sa/token") || return 1
  [ -n "$token" ] || return 1
  curl -fsS --cacert "$sa/ca.crt" --connect-timeout 5 --max-time 10 \
    -H @<(printf 'Authorization: %s %s\n' Bearer "$token") "$@"
}
has_restore_completed() { [[ ${1//[[:space:]]/} == *'"nebula.kubeblocks.io/br-restore-completed":"true"'* ]]; }
restore_completed() {
  local body
  body=$(kube "$1" 2>/dev/null) || return 1
  has_restore_completed "$body"
}
mark_restore_completed() {
  kube --retry 5 --retry-connrefused -X PATCH -H 'Content-Type: application/merge-patch+json' \
    -d '{"metadata":{"annotations":{"nebula.kubeblocks.io/br-restore-completed":"true"}}}' "$1" >/dev/null
}

delete_signals() {
  local host deadline reply
  while IFS= read -r host; do
    deadline=$((SECONDS + ${NEBULA_BR_SIGNAL_TIMEOUT:-600}))
    while true; do
      if reply=$(curl -fsS --max-time 10 "http://$host:8999/deleteSignal") &&
         [ "$reply" = "signal file deleted successfully" ]; then break; fi
      (( SECONDS < deadline )) || fail "Timed out deleting restore signal on $host"
      sleep 3
    done
  done <<< "$1"
}

metad=$(csv_hosts "${NEBULA_METAD_SVC:-}")
[ -n "$metad" ] || fail "NEBULA_METAD_SVC is empty"
if [ "${IS_STORAGED:-}" != "true" ]; then
  env_url=$(kube_env_url "$metad" || true)
  deadline=$((SECONDS + ${NEBULA_BR_GUARD_TIMEOUT:-120}))
  while true; do
    if metad_agents_ready "$metad"; then
      echo "All metad restore agents are reachable. storaged will run BR restore."; exit 0
    fi
    # A late postReady Job may start after storaged has cleared the signals.
    if [ -n "$env_url" ] && restore_completed "$env_url"; then
      echo "NebulaGraph BR restore already completed for this cluster."; exit 0
    fi
    (( SECONDS < deadline )) || break
    sleep 3
  done
  msg="NebulaGraph BR restore needs ALL components in restore mode, but metad ${failed_metad} is not. Set restore parameter dataprotection.kubeblocks.io/source-target-name=<any>."
  echo "$msg"
  term_log="${DP_TERMINATION_LOG:-/dev/termination-log}"
  if [ -w "$term_log" ]; then echo "$msg" > "$term_log"; fi
  exit 1
fi

graphd=$(csv_hosts "${GRAPHD_POD_FQDNS:-}")
storaged=$(csv_hosts "${STORAGED_POD_FQDNS:-}")
[ -n "$graphd" ] || fail "GRAPHD_POD_FQDNS is empty"
[ -n "$storaged" ] || fail "STORAGED_POD_FQDNS is empty"
env_url=$(kube_env_url "$metad") || fail "Cannot derive metad env ConfigMap URL from NEBULA_METAD_SVC"
env_body=$(kube --retry 5 --retry-connrefused "$env_url") || fail "Failed to read restore status from $env_url"
if has_restore_completed "$env_body"; then
  echo "NebulaGraph BR restore already completed for this cluster."; exit 0
fi

toolConfig=${DATASAFED_CONF:-/etc/datasafed/datasafed.conf}
function getToolConfigValue() {
  local var=$1
  cat "$toolConfig" | { grep "${var}[[:space:]]*=" || true; } | awk '{print $NF}'
}
access_key_id=$(getToolConfigValue access_key_id)
secret_access_key=$(getToolConfigValue secret_access_key)
endpoint=$(getToolConfigValue endpoint)
bucket=$(getToolConfigValue root)
region=$(getToolConfigValue region)
region_flag=""
if [ -n "$region" ] && [ "$region" != "=" ]; then region_flag="--s3.region=$region"; fi

export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH=${DP_BACKUP_BASE_PATH}
backup_name=$(datasafed list -d / | sort -Vr | sed -n '1p')
backup_name=$(basename $backup_name)
meta_ep=$(echo $NEBULA_METAD_SVC | cut -d',' -f1)
br restore full --meta ${meta_ep} --s3.endpoint "${endpoint}" \
  --storage="s3://${bucket}/${DP_BACKUP_BASE_PATH}" --s3.access_key="${access_key_id}" \
  --s3.secret_key="${secret_access_key}" --name ${backup_name} ${region_flag}

sleep 10; delete_signals "$metad"
sleep 5; delete_signals "$graphd"
delete_signals "$storaged"
mark_restore_completed "$env_url" || fail "Failed to mark restore completed on $env_url"
