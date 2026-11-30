#!/usr/bin/env bash
#
# E2E Test Suite for InfluxDB Backup and Restore (Standalone & Cluster)
# Covers:
#  - Standalone (v2): Full backup, Selective backup, Selective restore to new bucket
#  - Cluster (v1): Full backup (dedup), Selective backup, Selective restore with selection,
#                  Selective restore with auto-discovery (multiline regex test), Legacy aliases
#
set -euo pipefail

KUBECONFIG="${KUBECONFIG:-$HOME/.kube/k3d-k2.yaml}"
NAMESPACE="${NAMESPACE:-kubeblocks-cloud-ns}"
TIMEOUT="${TIMEOUT:-300}"
STANDALONE_CLUSTER="${STANDALONE_CLUSTER:-e2e-influxdb-standalone}"
CLUSTER_CLUSTER="${CLUSTER_CLUSTER:-e2e-influxdb-cluster}"
CHART_VERSION="${CHART_VERSION:-1.0.4}"
CLEANUP="${CLEANUP:-true}"

echo "=========================================================="
echo " Starting InfluxDB Backup & Restore E2E Test Suite"
echo " Kubeconfig: ${KUBECONFIG}"
echo " Namespace:  ${NAMESPACE}"
echo "=========================================================="

k() {
  kubectl --kubeconfig="${KUBECONFIG}" -n "${NAMESPACE}" "$@"
}

wait_backup_completed() {
  local backup_name="$1"
  local max_wait="${2:-120}"
  echo "Waiting for Backup ${backup_name} to complete (up to ${max_wait}s)..."
  local count=0
  while [[ $count -lt $max_wait ]]; do
    local phase
    phase=$(k get backup "${backup_name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == "Completed" ]]; then
      echo "  Backup ${backup_name} completed successfully."
      return 0
    elif [[ "$phase" == "Failed" ]]; then
      echo "ERROR: Backup ${backup_name} failed!" >&2
      k describe backup "${backup_name}" >&2
      return 1
    fi
    sleep 3
    count=$((count + 3))
  done
  echo "ERROR: Timed out waiting for Backup ${backup_name}" >&2
  k get backup "${backup_name}" -o yaml >&2
  return 1
}

wait_restore_completed() {
  local restore_name="$1"
  local max_wait="${2:-120}"
  echo "Waiting for Restore ${restore_name} to complete (up to ${max_wait}s)..."
  local count=0
  while [[ $count -lt $max_wait ]]; do
    local phase
    phase=$(k get restore "${restore_name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == "Completed" ]]; then
      echo "  Restore ${restore_name} completed successfully."
      return 0
    elif [[ "$phase" == "Failed" ]]; then
      echo "ERROR: Restore ${restore_name} failed!" >&2
      k describe restore "${restore_name}" >&2
      return 1
    fi
    sleep 3
    count=$((count + 3))
  done
  echo "ERROR: Timed out waiting for Restore ${restore_name}" >&2
  k get restore "${restore_name}" -o yaml >&2
  return 1
}

wait_pod_ready() {
  local pod="$1"
  local timeout="${2:-300}"
  echo "Waiting for pod ${pod} to be created and Ready (up to ${timeout}s)..."
  local count=0
  while [[ $count -lt $timeout ]]; do
    if k get pod "${pod}" >/dev/null 2>&1; then
      if k wait --for=condition=Ready pod "${pod}" --timeout=5s >/dev/null 2>&1; then
        echo "  Pod ${pod} is Ready."
        return 0
      fi
    fi
    sleep 3
    count=$((count + 3))
  done
  echo "ERROR: Timed out waiting for pod ${pod}" >&2
  k describe pod "${pod}" >&2 || true
  return 1
}

# Cleanup hook on exit if requested
cleanup_e2e() {
  if [[ "${CLEANUP}" == "true" ]]; then
    echo "--- Cleaning up E2E temporary resources ---"
    k delete backup -l e2e-test=influxdb --ignore-not-found=true
    k delete restore -l e2e-test=influxdb --ignore-not-found=true
    # Only delete clusters if we created dedicated ones
    if [[ "${STANDALONE_CLUSTER}" == "e2e-influxdb-standalone" ]]; then
      k patch cluster "${STANDALONE_CLUSTER}" -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type=merge 2>/dev/null || true
      k delete cluster "${STANDALONE_CLUSTER}" --ignore-not-found=true
    fi
    if [[ "${CLUSTER_CLUSTER}" == "e2e-influxdb-cluster" ]]; then
      k patch cluster "${CLUSTER_CLUSTER}" -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type=merge 2>/dev/null || true
      k delete cluster "${CLUSTER_CLUSTER}" --ignore-not-found=true
    fi
  fi
}

# Check if target clusters exist or create them
ensure_clusters() {
  echo ">>> Phase 1: Ensuring clusters are running..."
  k delete backup -l e2e-test=influxdb --ignore-not-found=true 2>/dev/null || true
  k delete restore -l e2e-test=influxdb --ignore-not-found=true 2>/dev/null || true

  # Check standalone
  if ! k get cluster "${STANDALONE_CLUSTER}" >/dev/null 2>&1; then
    echo "Deploying standalone cluster ${STANDALONE_CLUSTER}..."
    cat <<EOF | k apply -f -
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: ${STANDALONE_CLUSTER}
  namespace: ${NAMESPACE}
  labels:
    e2e-test: influxdb
spec:
  clusterDef: influxdb
  topology: standalone
  terminationPolicy: WipeOut
  componentSpecs:
    - name: influxdb
      componentDef: influxdb-${CHART_VERSION}
      serviceVersion: 2.7.11
      replicas: 1
      resources:
        limits: { cpu: "500m", memory: "512Mi" }
        requests: { cpu: "200m", memory: "256Mi" }
      volumeClaimTemplates:
        - name: data
          spec:
            accessModes: [ReadWriteOnce]
            resources: { requests: { storage: 2Gi } }
EOF
  fi

  # Check cluster
  if ! k get cluster "${CLUSTER_CLUSTER}" >/dev/null 2>&1; then
    echo "Deploying distributed cluster ${CLUSTER_CLUSTER}..."
    cat <<EOF | k apply -f -
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: ${CLUSTER_CLUSTER}
  namespace: ${NAMESPACE}
  labels:
    e2e-test: influxdb
spec:
  clusterDef: influxdb
  topology: cluster
  terminationPolicy: WipeOut
  componentSpecs:
    - name: influxdb-meta
      componentDef: influxdb-meta-${CHART_VERSION}
      serviceVersion: 1.8.10
      replicas: 3
      resources:
        limits: { cpu: "500m", memory: "512Mi" }
        requests: { cpu: "200m", memory: "256Mi" }
      volumeClaimTemplates:
        - name: data
          spec:
            accessModes: [ReadWriteOnce]
            resources: { requests: { storage: 2Gi } }
    - name: influxdb-data
      componentDef: influxdb-data-${CHART_VERSION}
      serviceVersion: 1.8.10
      replicas: 2
      resources:
        limits: { cpu: "500m", memory: "512Mi" }
        requests: { cpu: "200m", memory: "256Mi" }
      volumeClaimTemplates:
        - name: data
          spec:
            accessModes: [ReadWriteOnce]
            resources: { requests: { storage: 2Gi } }
EOF
  fi

  wait_pod_ready "${STANDALONE_CLUSTER}-influxdb-0" "${TIMEOUT}"
  wait_pod_ready "${CLUSTER_CLUSTER}-influxdb-data-0" "${TIMEOUT}"
  wait_pod_ready "${CLUSTER_CLUSTER}-influxdb-data-1" "${TIMEOUT}"

  # Ensure backupRepoName is set on BackupPolicies
  for bp in "${STANDALONE_CLUSTER}-influxdb-backup-policy" "${CLUSTER_CLUSTER}-influxdb-data-backup-policy"; do
    for _ in $(seq 1 15); do
      if k get backuppolicy "$bp" >/dev/null 2>&1; then
        k patch backuppolicy "$bp" --type=merge -p '{"spec":{"backupRepoName":"kb-10-backuprepo-rp1"}}' 2>/dev/null || true
        break
      fi
      sleep 2
    done
  done
}

test_standalone() {
  echo ">>> Phase 2: Testing Standalone InfluxDB (v2.7.11)..."
  local pod="${STANDALONE_CLUSTER}-influxdb-0"
  local pass
  pass=$(k get secret "${STANDALONE_CLUSTER}-influxdb-account-admin" -o jsonpath='{.data.password}' | base64 -d)

  echo "Seeding test data into standalone..."
  k exec "${pod}" -c influxdb -- bash -c "
    export INFLUX_TOKEN='${pass}'
    export INFLUX_ORG='primary'
    influx bucket create -n e2ebucket1 -o primary 2>/dev/null || true
    influx bucket create -n e2ebucket2 -o primary 2>/dev/null || true
    influx write -b e2ebucket1 -o primary 'cpu,host=e2eA usage_user=75.5'
    influx write -b e2ebucket2 -o primary 'mem,host=e2eA total=32000'
  "

  echo "1. Full Backup (method: full)..."
  local full_bk="e2e-standalone-full-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${full_bk}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${STANDALONE_CLUSTER}-influxdb-backup-policy
  backupMethod: full
EOF
  wait_backup_completed "${full_bk}"

  echo "2. Selective Backup (method: selective)..."
  local sel_bk="e2e-standalone-sel-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${sel_bk}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${STANDALONE_CLUSTER}-influxdb-backup-policy
  backupMethod: selective
  parameters:
    - name: selection
      value: '"primary"/"e2ebucket1"'
EOF
  wait_backup_completed "${sel_bk}"

  echo "3. Selective Restore (into new_bucket: e2ebucket1_restored)..."
  # Clean up existing restored bucket if present from a previous run
  k exec "${pod}" -c influxdb -- bash -c "
    export INFLUX_TOKEN='${pass}'
    export INFLUX_ORG='primary'
    b_id=\$(influx bucket list -n e2ebucket1_restored --hide-headers 2>/dev/null | awk '{print \$1}')
    if [[ -n \"\$b_id\" ]]; then
      influx bucket delete --id \"\$b_id\" || true
    fi
  "
  local sel_res="e2e-standalone-res-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Restore
metadata:
  name: ${sel_res}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backup:
    name: ${sel_bk}
    namespace: ${NAMESPACE}
  parameters:
    - name: selection
      value: '"primary"/"e2ebucket1"'
    - name: new_bucket
      value: 'e2ebucket1_restored'
  containerResources: {}
  readyConfig:
    connectionCredential:
      passwordKey: password
      secretName: ${STANDALONE_CLUSTER}-influxdb-account-admin
      usernameKey: username
    jobAction:
      target:
        podSelector:
          matchLabels:
            app.kubernetes.io/instance: ${STANDALONE_CLUSTER}
            app.kubernetes.io/managed-by: kubeblocks
            apps.kubeblocks.io/component-name: influxdb
EOF
  wait_restore_completed "${sel_res}"

  echo "Verifying standalone restored data..."
  local res_val
  res_val=$(k exec "${pod}" -c influxdb -- bash -c "
    export INFLUX_TOKEN='${pass}'
    export INFLUX_ORG='primary'
    influx query 'from(bucket:\"e2ebucket1_restored\") |> range(start: -1h)'
  ")
  if ! echo "$res_val" | grep -q '75.5'; then
    echo "ERROR: Restored data did not match! Got: $res_val" >&2
    return 1
  fi
  echo "  Standalone verification passed!"
}

test_cluster() {
  echo ">>> Phase 3: Testing Cluster InfluxDB (v1.8.10)..."
  local pod="${CLUSTER_CLUSTER}-influxdb-data-0"
  local pass
  pass=$(k get secret "${CLUSTER_CLUSTER}-influxdb-data-account-admin" -o jsonpath='{.data.password}' | base64 -d)

  echo "Seeding test data into cluster..."
  k exec "${pod}" -c influxdb-data -- bash -c "
    export INFLUX_USER=admin
    export INFLUX_PASSWORD='${pass}'
    influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -execute 'DROP DATABASE e2e_alpha' 2>/dev/null || true
    influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -execute 'DROP DATABASE e2e_beta' 2>/dev/null || true
    influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -execute 'CREATE DATABASE e2e_alpha'
    influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -execute 'CREATE DATABASE e2e_beta'
    influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -execute 'CREATE RETENTION POLICY two_hours ON e2e_beta DURATION 2h REPLICATION 2'
    for i in \$(seq 1 20); do
      influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -database e2e_alpha -execute \"INSERT sensor,id=\$i val=10\$i\"
      influx -username \"\$INFLUX_USER\" -password \"\$INFLUX_PASSWORD\" -database e2e_beta -execute \"INSERT INTO two_hours network,id=\$i bytes=20\$i\"
    done
  "

  echo "1. Full Backup (unified method: full)..."
  local full_bk="e2e-cluster-full-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${full_bk}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${CLUSTER_CLUSTER}-influxdb-data-backup-policy
  backupMethod: full
EOF
  wait_backup_completed "${full_bk}"

  echo "2. Selective Backup (unified method: selective)..."
  local sel_bk="e2e-cluster-sel-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${sel_bk}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${CLUSTER_CLUSTER}-influxdb-data-backup-policy
  backupMethod: selective
  parameters:
    - name: selection
      value: '"e2e_alpha","e2e_beta"/"two_hours"'
EOF
  wait_backup_completed "${sel_bk}"

  echo "3. Selective Restore with explicit selection (e2e_alpha)..."
  k exec "${pod}" -c influxdb-data -- influx -username admin -password "${pass}" -execute "DROP DATABASE e2e_alpha"
  local sel_res="e2e-cluster-res-sel-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Restore
metadata:
  name: ${sel_res}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backup:
    name: ${sel_bk}
    namespace: ${NAMESPACE}
  parameters:
    - name: selection
      value: '"e2e_alpha"'
  containerResources: {}
  readyConfig:
    connectionCredential:
      passwordKey: password
      secretName: ${CLUSTER_CLUSTER}-influxdb-data-account-admin
      usernameKey: username
    jobAction:
      target:
        podSelector:
          matchLabels:
            app.kubernetes.io/instance: ${CLUSTER_CLUSTER}
            app.kubernetes.io/managed-by: kubeblocks
            apps.kubeblocks.io/component-name: influxdb-data
EOF
  wait_restore_completed "${sel_res}"

  local count_alpha
  count_alpha=$(k exec "${pod}" -c influxdb-data -- influx -username admin -password "${pass}" -database e2e_alpha -format csv -execute "SELECT count(val) FROM sensor" | tail -n 1 | cut -d',' -f3)
  if [[ "$count_alpha" != "20" ]]; then
    echo "ERROR: Restored points in e2e_alpha mismatch! Got: $count_alpha, expected: 20" >&2
    return 1
  fi
  echo "  Explicit selection restore passed (e2e_alpha = 20 points)."

  echo "4. Selective Restore with auto-discovery (no selection, testing multiline regex fix)..."
  k exec "${pod}" -c influxdb-data -- bash -c "
    influx -username admin -password '${pass}' -execute 'DROP DATABASE e2e_alpha'
    influx -username admin -password '${pass}' -execute 'DROP DATABASE e2e_beta'
  "
  local auto_res="e2e-cluster-res-auto-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Restore
metadata:
  name: ${auto_res}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backup:
    name: ${sel_bk}
    namespace: ${NAMESPACE}
  containerResources: {}
  readyConfig:
    connectionCredential:
      passwordKey: password
      secretName: ${CLUSTER_CLUSTER}-influxdb-data-account-admin
      usernameKey: username
    jobAction:
      target:
        podSelector:
          matchLabels:
            app.kubernetes.io/instance: ${CLUSTER_CLUSTER}
            app.kubernetes.io/managed-by: kubeblocks
            apps.kubeblocks.io/component-name: influxdb-data
EOF
  wait_restore_completed "${auto_res}"

  count_alpha=$(k exec "${pod}" -c influxdb-data -- influx -username admin -password "${pass}" -database e2e_alpha -format csv -execute "SELECT count(val) FROM sensor" | tail -n 1 | cut -d',' -f3)
  local count_beta
  count_beta=$(k exec "${pod}" -c influxdb-data -- influx -username admin -password "${pass}" -database e2e_beta -format csv -execute 'SELECT count(bytes) FROM "two_hours".network' | tail -n 1 | cut -d',' -f3)
  local beta_rps
  beta_rps=$(k exec "${pod}" -c influxdb-data -- influx -username admin -password "${pass}" -database e2e_beta -format csv -execute 'SHOW RETENTION POLICIES')

  if [[ "$count_alpha" != "20" || "$count_beta" != "20" ]]; then
    echo "ERROR: Auto-discovery restore mismatch! alpha=$count_alpha, beta=$count_beta" >&2
    return 1
  fi
  if ! echo "$beta_rps" | grep -q '^autogen,0s,168h0m0s,.*,true$' || ! echo "$beta_rps" | grep -q '^two_hours,2h0m0s,1h0m0s,2,false$'; then
    echo "ERROR: Restored retention policies mismatch on e2e_beta! Got:" >&2
    echo "$beta_rps" >&2
    return 1
  fi
  echo "  Auto-discovery restore passed (e2e_alpha=20, e2e_beta=20, RP metadata preserved)."

  echo "5. Testing legacy compatibility aliases (export & export-selective)..."
  local legacy_exp="e2e-cluster-legacy-exp-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${legacy_exp}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${CLUSTER_CLUSTER}-influxdb-data-backup-policy
  backupMethod: export
EOF
  wait_backup_completed "${legacy_exp}"

  local legacy_sel="e2e-cluster-legacy-sel-$(date +%s)"
  cat <<EOF | k apply -f -
apiVersion: dataprotection.kubeblocks.io/v1alpha1
kind: Backup
metadata:
  name: ${legacy_sel}
  namespace: ${NAMESPACE}
  labels: { e2e-test: influxdb }
spec:
  backupPolicyName: ${CLUSTER_CLUSTER}-influxdb-data-backup-policy
  backupMethod: export-selective
  parameters:
    - name: selection
      value: '"e2e_alpha"'
EOF
  wait_backup_completed "${legacy_sel}"

  echo "  Legacy aliases verification passed!"
}

# Main execution
ensure_clusters
test_standalone
test_cluster

echo "=========================================================="
echo " All InfluxDB E2E Tests Succeeded!"
echo "=========================================================="
