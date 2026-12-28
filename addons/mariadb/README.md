# Mariadb

MariaDB is a high performance open source relational database management system that is widely used for web and application servers

## Features In KubeBlocks

### Lifecycle Management

| Horizontal<br/>scaling | Vertical <br/>scaling | Expand<br/>volume | Restart   | Stop/Start | Configure | Expose | Switchover |
|------------------------|-----------------------|-------------------|-----------|------------|-----------|--------|------------|
| No (Standalone Only)   | Yes                   | Yes               | Yes       | Yes        | No        | Yes    | No         |

### Versions

| Versions |
|----------|
| 10.6.15 |

## Prerequisites

- Kubernetes cluster >= v1.21
- `kubectl` installed, refer to [K8s Install Tools](https://kubernetes.io/docs/tasks/tools/)
- Helm, refer to [Installing Helm](https://helm.sh/docs/intro/install/)
- KubeBlocks installed and running, refer to [Install Kubeblocks](../docs/prerequisites.md)
- Zookeeper Addon Enabled, refer to [Install Addons](../docs/install-addon.md)
- Create K8s Namespace `demo`, to keep resources created in this tutorial isolated:

  ```bash
  kubectl create ns demo
  ```

## Examples

### Create

Create a mariadb cluster with ONE replica:

```yaml
# cat examples/mariadb/cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: mariadb-cluster
  namespace: demo
spec:
  terminationPolicy: Delete
  componentSpecs:
    - name: mariadb
      componentDef: mariadb
      # [!Note]
      # Replicate Mode for MariaDB is not supported yet. Please set replicas to '1'
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "0.5Gi"
        requests:
          cpu: "0.5"
          memory: "0.5Gi"
      # Specifies a list of PersistentVolumeClaim templates that define the storage
      # requirements for the Component.
      volumeClaimTemplates:
        # Refers to the name of a volumeMount defined in
        # `componentDefinition.spec.runtime.containers[*].volumeMounts
        - name: data
          spec:
            # The name of the StorageClass required by the claim.
            # If not specified, the StorageClass annotated with
            # `storageclass.kubernetes.io/is-default-class=true` will be used by default
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                # Set the storage size as needed
                storage: 20Gi
```

```bash
kubectl apply -f examples/mariadb/cluster.yaml
```

### Vertical scaling

Vertical scaling up or down specified components requests and limits cpu or memory resource in the cluster

```yaml
# cat examples/mariadb/verticalscale.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: mariadb-verticalscaling
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mariadb-cluster
  type: VerticalScaling
  # Lists VerticalScaling objects, each specifying a component and its desired compute resources for vertical scaling.
  verticalScaling:
  - componentName: mariadb
    # VerticalScaling refers to the process of adjusting the compute resources (e.g., CPU, memory) allocated to a Component. It defines the parameters required for the operation.
    requests:
      cpu: '1'
      memory: 1Gi
    limits:
      cpu: '1'
      memory: 1Gi

```

```bash
kubectl apply -f examples/mariadb/verticalscale.yaml
```

### Expand volume

Increase size of volume storage with the specified components in the cluster

```yaml
# cat examples/mariadb/volumeexpand.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: mariadb-volumeexpansion
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mariadb-cluster
  type: VolumeExpansion
  # Lists VolumeExpansion objects, each specifying a component and its corresponding volumeClaimTemplates that requires storage expansion.
  volumeExpansion:
    # Specifies the name of the Component.
  - componentName: mariadb
    # volumeClaimTemplates specifies the storage size and volumeClaimTemplate name.
    volumeClaimTemplates:
    - name: data
      storage: 30Gi

```

```bash
kubectl apply -f examples/mariadb/volumeexpand.yaml
```

### Restart

Restart the specified components in the cluster

```yaml
# cat examples/mariadb/restart.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: mariadb-restart
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mariadb-cluster
  type: Restart
  # Lists Components to be restarted. ComponentOps specifies the Component to be operated on.
  restart:
    # Specifies the name of the Component.
  - componentName: mariadb

```

```bash
kubectl apply -f examples/mariadb/restart.yaml
```

### Stop

Stop the cluster and release all the pods of the cluster, but the storage will be reserved

```yaml
# cat examples/mariadb/stop.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: mariadb-stop
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mariadb-cluster
  type: Stop

```

```bash
kubectl apply -f examples/mariadb/stop.yaml
```

### Start

Start the stopped cluster

```yaml
# cat examples/mariadb/start.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: mariadb-start
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mariadb-cluster
  type: Start

```

```bash
kubectl apply -f examples/mariadb/start.yaml
```

### Delete

If you want to delete the cluster and all its resource, you can modify the termination policy and then delete the cluster

```bash
kubectl patch cluster -n demo mariadb-cluster -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type="merge"

kubectl delete cluster -n demo mariadb-cluster
```

## MariaDB readiness

In `standalone`, `replication`, and `galera`, the `mariadb` container's `readinessProbe`
checks `/proc/net/tcp` and `/proc/net/tcp6` for a local TCP listener on port 3306.
This keeps the Pod unready while `mariadb-upgrade`, recovery, or a Galera state
snapshot transfer (SST) delays startup. The container has no `livenessProbe` or
`startupProbe`, so probe failures cannot restart it during these operations.

Keep `port=3306`, `skip_networking=OFF`, and `hostNetwork` disabled. A loopback
listener counts as ready so that `OrderedReady` can start the next replica.
The probe does not check replication progress.

Existing clusters keep their current `ComponentDefinition`. Explicitly switching
to a version that includes the probe triggers a rolling recreation of the Pods.

## Galera SST (mariabackup)

New Galera clusters use `galera.sst.method=mariabackup` so the donor can
continue serving writes during a state snapshot transfer (SST). Keep **at
least 50% of the PVC free**. The joiner stages a full backup in `.sst` while
the old data is still present. Use [VolumeExpansion](#expand-volume) before
rebuilding or scaling if needed.

| Helm value | Default | When to change it |
| --- | --- | --- |
| `galera.sst.method` | `mariabackup` | Select `rsync` for rollback or a cross-major upgrade. The donor blocks writes during rsync SST. |
| `galera.sst.useMemory` | Empty | Set a positive size such as `256M` to override the prepare budget. The default is 15% of the container limit, rounded down to 8M and bounded to 64M–512M (72M for 512Mi, 128M without a limit). |
| `galera.sst.backupThreads` | Empty | Set a positive integer such as `2` if the donor has spare CPU. Empty keeps the upstream single thread. |

On MariaDB `11.4.5`, the upstream memory regression [MDEV-36213](https://jira.mariadb.org/browse/MDEV-36213)
can cause a donor with a 512Mi limit to run out of memory during consecutive
physical SSTs. Use MariaDB `11.4.6` or later (default `11.4.10`) or set the
container memory limit to at least 1Gi.

Online `kb_sst` rotation via `secretRefRevision` without restarting `mariadbd`
requires binding an external `secretRef` (and setting an initial
`secretRefRevision`) when `kb_sst` is first initialized—at cluster creation, or
in the same `Cluster` update that switches an existing cluster to a
`componentDef` with `kb_sst`. Clusters that initialize `kb_sst` with an
auto-generated Secret cannot attach an external `secretRef` later for online
rotation. Wait until all members are `Synced` before rotating the password.
Update the external Secret, then increment
`secretRefRevision` (updating the external Secret alone does not refresh
`apps.kubeblocks.io/secret-revision` or trigger rotation). KubeBlocks updates
`'kb_sst'@'localhost'` on every Pod and, in `mariabackup` mode, refreshes
`wsrep_sst_auth` in memory without restarting `mariadbd`. If an unreachable
Pod leaves `SystemAccountProvision=False` mid-rotation, wait for controller
retries to converge or rotate to a new password distinct from the previous one
before rolling back; do not revert directly to the old password while
unconverged, or KubeBlocks may match the prior password hash and skip
rewriting already-updated Pods. Session logging controls suppress built-in
replication and query logs (`galera.cache`, binlog, `general_log`, and
`slow_query_log`), not optional audit plugins such as `server_audit` or
`sql_errlog` or `performance_schema` statement consumers. External passwords
must not contain whitespace, control characters, `#`, `;`, `\`, `'`, `"`, or a
backtick (`` ` ``).

### Migrate an existing rsync cluster

1. Verify that all members are `Synced` in the `Primary` component, run the
   same major version and have enough `gcache.size` for incremental state
   transfers (IST) throughout the rolling restart. Confirm before switching
   that no user tables exist in databases named `log`, `binlog` or `tmp`,
   which `mariabackup` mode excludes via `--ignore-db-dirs`.
2. Run `helm upgrade`. The old ComponentDefinition still uses the fixed-name
   templates pinned to `rsync`, and `mariadb-galera-pd` now lists
   `wsrep_sst_method` as a static parameter. **Before changing `componentDef`**,
   submit a Reconfigure OpsRequest to set `wsrep_sst_method=rsync`, even if
   the running nodes already use `rsync`. Wait for the request to succeed and
   confirm `wsrep_sst_method: rsync` in the Galera component's
   `ComponentParameter.spec.desired.assignments`. Changing `componentDef`
   re-renders `my.cnf` from a new template that defaults to `mariabackup`.
   The saved assignment keeps `rsync` in effect until the SST account is ready.
3. Set the Galera component's `Cluster.spec.componentSpecs[*].componentDef`
   to `mariadb-galera-<chart-version>`. KubeBlocks creates the
   `<cluster>-<comp>-account-kb-sst` Secret and rolls the pods serially
   (`Serial`). Each pod starts with the saved `rsync` override.
4. Wait for the rollout to finish and confirm the Secret exists. On each node,
   run `SHOW GRANTS FOR 'kb_sst'@'localhost';` and check for `RELOAD`, `PROCESS`,
   `LOCK TABLES` and `BINLOG MONITOR` on `*.*`. If any pod started before the
   optional Secret was available and the grants are missing, restart that pod
   after the Secret is ready so its watcher provisions the account locally.
   Recheck the grants on every node before proceeding.
5. Submit a Reconfigure OpsRequest to set `wsrep_sst_method=mariabackup`.
   Wait for the serial restart to finish without scaling or forcing a pod down.
   Before rebuilding any node, verify that `SELECT @@wsrep_sst_method;` returns
   `mariabackup` on every member and all members are `Synced` in the `Primary`
   component.

### Upgrade or roll back

Keep mariabackup within one major version. In a low-traffic window **before
each major version change** (11.4 → 11.8 → 12.0), use Reconfigure to set
`wsrep_sst_method=rsync` and wait for all nodes to converge. Redo formats
can differ across these versions. Roll the upgrade, complete `mariadb-upgrade`
on all nodes, then switch back to `mariabackup` in a low-traffic window.

For emergency rollback, use the same Reconfigure switch to `rsync`. Each
restarted member removes `/run/mariadb-sst/sst.cnf` and starts without the
extra file. To change the default for new clusters, set `galera.sst.method=rsync`.
