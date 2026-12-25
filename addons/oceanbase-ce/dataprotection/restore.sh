#!/usr/bin/env bash
export PATH="$PATH:$DP_DATASAFED_BIN_PATH"
export DATASAFED_BACKEND_BASE_PATH=${DP_BACKUP_BASE_PATH}

SUBDOMAIN=${OB_COMPONENT_NAME}-headless

tenant_restored_signal=/home/admin/workdir/restore-primary.done


echo "Wait for a while before restoring cluster."
sleep 30
primary_host="${OB_COMPONENT_NAME}-0.${SUBDOMAIN}"
target_host="${primary_host}"


detect_mysql_bin
primaryCmd="${OB_MYSQL_BIN} -u root -P${DP_DB_PORT} -h ${primary_host} -p${OB_ROOT_PASSWD} -N -e"

echo "INFO: primary host: ${primary_host}, current pod host: ${DP_DB_HOST}, target host: ${target_host}"

mysql_cmd="${OB_MYSQL_BIN} -u root -P${DP_DB_PORT} -h ${target_host} -p${OB_ROOT_PASSWD} -N -e"

OlD_IFS=$IFS

archiveStatusFile="tenantStatus.dp"

function execute() {
  local sql=${1:?missing sql}
  while true; do
    echo "execute '${sql}'"
    res=`${mysql_cmd} "${sql}" 2>&1`
    if [[ $res != *"Server is initializing"* ]]; then
      break
      exit 1
    fi
    echo "$res"
    sleep 10
  done
}

function restoreTenant() {
  local tenant_name=${1:?missing tenant_name}
  local sql=${2:?missing restore sql}
  if [[ "$tenant_name" == "${TENANT_NAME}" ]]; then
    echo "INFO: drop init tenant ${tenant_name}"
    ${mysql_cmd} "SET SESSION ob_query_timeout=1000000000; DROP TENANT IF EXISTS ${TENANT_NAME} FORCE;" || return 1
  fi
  # A submission error may be ambiguous. Let postReady recheck the role before retrying.
  echo "INFO: execute restore SQL for tenant ${tenant_name}"
  ${mysql_cmd} "${sql}" >/dev/null 2>&1
}

function verifyTenantRestore() {
  local tenant_name=${1:?missing tenant name}
  local history restored_id current_id
  local success_row=$'^SUCCESS\t([0-9]+)$'

  # The sys job records the final outcome, including failures outside the tenant subtask.
  # Check its latest status so an older success cannot mask a failure.
  if ! history=$(${mysql_cmd} "SELECT STATUS, RESTORE_TENANT_ID FROM oceanbase.CDB_OB_RESTORE_HISTORY WHERE RESTORE_TENANT_NAME='${tenant_name}' AND TENANT_ID = 1 ORDER BY START_TIMESTAMP DESC, JOB_ID DESC LIMIT 1;" 2>/dev/null); then
    echo "ERROR: failed to query restore history for tenant ${tenant_name}"
    return 1
  fi
  if [[ ! $history =~ $success_row ]]; then
    echo "ERROR: restore tenant ${tenant_name} failed or success could not be confirmed" | tee -a restore.dp
    return 1
  fi
  restored_id=${BASH_REMATCH[1]}

  # The backup tenant ID can differ from the restored tenant ID.
  if ! current_id=$(${mysql_cmd} "SELECT tenant_id FROM oceanbase.DBA_OB_TENANTS WHERE tenant_name='${tenant_name}' AND tenant_type='USER' AND tenant_role IN ('PRIMARY', 'STANDBY') AND status='NORMAL';" 2>/dev/null); then
    echo "ERROR: failed to query restored tenant ${tenant_name}"
    return 1
  fi
  if [[ $current_id != "$restored_id" ]]; then
    echo "ERROR: could not confirm restored tenant ${tenant_name}"
    return 1
  fi
}

function executeSQLFile() {
  local sqlFile=${1}
  IFS=$'\n'
  for sql in `cat ${sqlFile}`; do
    IFS=$OlD_IFS
    execute "${sql}"
  done
}

function waitForPrimaryClusterRestore() {
  while true; do
    echo "INFO: wait primary cluster to restore data completed..."
    res=$(${primaryCmd} "SELECT count(*) FROM oceanbase.CDB_OB_RESTORE_PROGRESS;" | awk -F '\t' '{print}')
    if [[ $res -eq 0 ]];then
      break
    fi
    sleep 10
  done
}

function waitToPromotePrimary() {
  local tenant_name=${1}
  local time=0
  while true; do
    echo "INFO: wait to promote ${tenant_name} to PRIMARY."
    role=$(${primaryCmd} "select tenant_role from oceanbase.DBA_OB_TENANTS where tenant_name='${tenant_name}';" | awk -F '\t' '{print}')
    if [[ $role == "PRIMARY" ]] || [[ $time -gt 60 ]];then
      break
    fi
    time=$((time+10))
    sleep 10
  done
}

function pullArchiveStatusFile() {
  export DATASAFED_BACKEND_BASE_PATH=$(dirname ${DP_BACKUP_BASE_PATH})/archive
  if [ "$(datasafed list ${archiveStatusFile})" == "${archiveStatusFile}" ]; then
    # TODO: using archive path to replace?
    echo "INFO: pull archive status file ${archiveStatusFile}"
    datasafed pull ${archiveStatusFile} ${archiveStatusFile}
  fi
  export DATASAFED_BACKEND_BASE_PATH=${DP_BACKUP_BASE_PATH}
}

function getRestoreFragment() {
  local tenantName=${1:?missing tenant name}
  local scn=${2:?missing restore scn}
  if [ -z "${DP_RESTORE_TIME}" ]; then
    echo "SCN=${scn}"
    return
  fi
  if [ -f ${archiveStatusFile} ]; then
    while IFS= read -r line; do
      IFS=$OlD_IFS
      if [ -z "$line" ]; then
          continue
      fi
      tenant=$(json_get name "$line")
      if [ "${tenant}" == "${tenantName}" ]; then
          checkPointTime=$(json_get checkPointTime "$line")
          if [ $(date -d "${DP_RESTORE_TIME}" +%s) -gt $(date -d "${checkPointTime}" +%s) ]; then
            echo "TIME='$(date -d "${checkPointTime}" "+%Y-%m-%d %H:%M:%S")'"
            return
          fi
      fi
    done < ${archiveStatusFile}
  fi
  echo "TIME='${DP_RESTORE_TIME}'"
}

# step 1 ===> create unit config and resource pools.
echo "INFO: step 1 ===> INFO: check for instance bootstrap successfully."
echo "INFO: wait for bootstrap successfully."
waitTime=0
until ${mysql_cmd} "SELECT * FROM oceanbase.DBA_OB_TENANTS;"
do
  if [[ $waitTime -gt 300 ]];then
    echo "ERROR: wait for bootstrap failed, wait time: ${waitTime}s"
    exit 1
  fi
  echo "INFO: wait for bootstrap successfully, wait time: ${waitTime}s"
  sleep 5
  waitTime=$((waitTime+5))
done

echo "INFO: step 2 ===> create unit config and resource pools, restore tenants."

unitSQLFile="create_unit.sql"
resourcePoolSQLFile="create_resource_pool.sql"
datasafed pull "/${unitSQLFile}" ${unitSQLFile}
datasafed pull "/${resourcePoolSQLFile}" ${resourcePoolSQLFile}
executeSQLFile ${unitSQLFile}
executeSQLFile ${resourcePoolSQLFile}

# TODO: restore specified tenants
# step 2 ===> restore all tenants
# isPrimaryCluster=$(checkIsPrimaryCluster)
analysisToolConfig
pullArchiveStatusFile
# global_comp_index=$(echo $OB_COMPONENT_NAME | awk -F '-' '{print $(NF)}')
extras=$(cat /dp_downward/status_extras)
length=$(json_array_len "$extras")
index=$((length-1))
awaited_tenants=()
for i in $(seq 0 ${index}); do
  if [[ -f ${tenant_restored_signal} ]]; then
    echo "INFO: primary cluster has been restored, skip the restore process."
    continue
  fi
  tenant_name=$(json_array_get "$i" name "$extras")
  tenant_id=$(json_array_get "$i" tenantId "$extras")
  minRestoreSCN=$(json_array_get "$i" minRestoreSCN "$extras")
  poolList=$(json_array_get "$i" poolList "$extras")
  archivePath=$(json_array_get "$i" archivePath "$extras")
  uri="$(getDestURL data "${tenant_name}"),$(getDestURL restoreFromArchive "${tenant_name}" "${tenant_id}" "${archivePath}")"
  restoreFragment=$(getRestoreFragment "${tenant_name}" "${minRestoreSCN}")
  if ! tenant_state=$(${mysql_cmd} "SELECT tenant_role, status FROM oceanbase.DBA_OB_TENANTS WHERE tenant_name='${tenant_name}' AND tenant_type='USER';" 2>/dev/null); then
    echo "ERROR: failed to query role for tenant ${tenant_name}"
    exit 1
  fi
  if [[ -n "$tenant_state" ]]; then
    # The role can switch to STANDBY before the sys restore job finishes.
    case "$tenant_state" in
      $'PRIMARY\tNORMAL'|$'STANDBY\tNORMAL')
        echo "INFO: tenant ${tenant_name} already ${tenant_state%%$'\t'*}, skipping RESTORE"
        ;;
      $'RESTORE\tRESTORE'|$'RESTORE\tNORMAL'|$'STANDBY\tRESTORE'|$'PRIMARY\tRESTORE')
        awaited_tenants+=("$tenant_name")
        echo "INFO: tenant ${tenant_name} in RESTORE state, skipping RESTORE command"
        ;;
      *)
        echo "ERROR: tenant ${tenant_name} exists with unexpected role or status '${tenant_state}'"
        exit 1
        ;;
    esac
    continue
  fi
  echo "INFO: start to restore tenant ${tenant_name} until ${restoreFragment}"
  if ! restoreTenant "${tenant_name}" "SET SESSION ob_query_timeout=1000000000; ALTER SYSTEM RESTORE ${tenant_name} FROM '${uri}' UNTIL ${restoreFragment} WITH 'pool_list=${poolList}'"; then
    echo "ERROR: failed to submit restore for tenant ${tenant_name}"
    exit 1
  fi
  awaited_tenants+=("$tenant_name")
  echo "INFO: restoring tenant ${tenant_name}"
done

if [[ ${#awaited_tenants[@]} -eq 0 ]]; then
  exit 0
fi

# step 3 ===> wait for restore jobs to finish
sleep 5
echo "INFO: step 3 ===> wait for restore jobs to finish."
while true; do
  if ! res=$(${mysql_cmd} "SELECT count(*) FROM oceanbase.CDB_OB_RESTORE_PROGRESS;" 2>/dev/null) || [[ ! $res =~ ^[0-9]+$ ]]; then
    echo "ERROR: failed to determine restore progress"
    exit 1
  fi
  if [[ $res =~ ^0+$ ]]; then
    break
  fi
  echo "INFO: wait for restore data completed, uncompleted job count: ${res}"
  sleep 10
done
sleep 5

# step 4 ===> verify both newly submitted and in-flight restores
echo "INFO: step 4 ===> verify restored tenants."
for tenant_name in "${awaited_tenants[@]}"; do
  if ! verifyTenantRestore "$tenant_name"; then
    exit 1
  fi
done
echo "INFO: restore data completed"
