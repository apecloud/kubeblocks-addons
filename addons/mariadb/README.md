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

New Galera clusters use `mariabackup` by default so the donor can
continue serving writes during a state snapshot transfer (SST). Keep **at
least 50% of the PVC free**. The joiner stages a full backup in `.sst` while
the old data is still present. Use [VolumeExpansion](#expand-volume) before
rebuilding or scaling if needed.

On MariaDB `11.4.5`, the upstream memory regression [MDEV-36213](https://jira.mariadb.org/browse/MDEV-36213)
can cause a donor with a 512Mi limit to run out of memory during consecutive
physical SSTs. Use MariaDB `11.4.6` or later (default `11.4.10`) or set the
container memory limit to at least 1Gi.

For controller-generated `kb_sst` accounts only (without an external
`secretRef`), change the password by updating `password` in the
`<cluster>-<comp>-account-kb-sst` Secret and restarting all Galera pods one at
a time. External `secretRef` supports initial injection only: password rotation
(including `secretRefRevision`) is unsupported, and do not manually edit the
derived Secret because the controller overwrites it from the external source.
Passwords must not contain whitespace, control characters, `#`, `;`, `\`, `'`,
`"` or backticks (`` ` ``).

### Migrate an existing rsync cluster

1. Check that all members are `Primary`/`Synced`, run the same major version
   and have enough `gcache.size` for IST throughout the rollout. Verify that
   no user databases are named `log`, `binlog` or `tmp`. The `mariabackup` mode
   excludes these directories.
2. Run `helm upgrade`. Existing clusters keep their fixed-name `rsync` templates.
   **Before switching `componentDef`**, use Reconfigure to persist
   `wsrep_sst_method=rsync` even if it is already active. Verify the setting in
   `ComponentParameter.spec.desired.assignments`.
3. Switch `componentDef` to `mariadb-galera-<chart-version>`. After the serial
   restart, verify that the `kb_sst` Secret exists and all members are `Synced`.
4. On each node, run `SHOW GRANTS FOR 'kb_sst'@'localhost';` and verify
   `RELOAD`, `PROCESS`, `LOCK TABLES` and `BINLOG MONITOR` on `*.*`.
5. Use Reconfigure to set `wsrep_sst_method=mariabackup`. Do not scale or
   rebuild nodes until every member is `Synced` and
   `SELECT @@wsrep_sst_method;` returns `mariabackup` on each node.

### Upgrade or roll back

Before each major version change (11.4 → 11.8 → 12.0) or for emergency
rollback, use Reconfigure to set `wsrep_sst_method=rsync` and wait for all
nodes to converge. After an upgrade, complete `mariadb-upgrade` on every
node before switching back to `mariabackup`.
