# Nebula

NebulaGraph is a popular open-source graph database that can handle large volumes of data with milliseconds of latency, scale up quickly, and have the ability to perform fast graph analytics.

## Features In KubeBlocks

### Lifecycle Management

| Horizontal<br/>scaling | Vertical <br/>scaling | Expand<br/>volume | Restart   | Stop/Start | Configure | Expose | Switchover |
|------------------------|-----------------------|-------------------|-----------|------------|-----------|--------|------------|
| Yes                    | Yes                   | Yes              | Yes       | Yes        | No       | Yes    | N/A      |

### Versions

| Versions |
|----------|
| 3.5.0    |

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

### [Create](cluster.yaml)

Create a nebula cluster with four components in orders: `metad`, `graphd`, `storaged` and `console`.

```bash
kubectl apply -f examples/nebula/cluster.yaml
```

To connect to the nebula cluster, you can use the following command.

1. Login to the console pod:

```bash
kubectl exec -it nebula-cluster-console-0 -- bash
```

2. Connect to the nebula cluster using the client

```bash
nebula-console --addr $GRAPHD_SVC_NAME --port $GRAPHD_SVC_PORT -u root -p nebula
```

### Horizontal scaling

#### [Scale-out](scale-out.yaml)

Horizontal scaling out nebula cluster by adding ONE more `graphd` replica:

```bash
kubectl apply -f examples/nebula/scale-out.yaml
```

#### [Scale-in](scale-in.yaml)

Horizontal scaling in nebula cluster by deleting ONE `graphd` replica:

```bash
kubectl apply -f examples/nebula/scale-in.yaml
```

### [Vertical scaling](verticalscale.yaml)

Vertical scaling up or down specified components requests and limits cpu or memory resource in the cluster

```bash
kubectl apply -f examples/nebula/verticalscale.yaml
```

### [Expand volume](volumeexpand.yaml)

Volume expansion is the ability to increase the size of a Persistent Volume Claim (PVC) after it's created. It is introduced in Kubernetes v1.11 and goes GA in Kubernetes v1.24. It allows Kubernetes users to simply edit their PersistentVolumeClaim objects  without requiring any downtime at all if possible.

> [!NOTE]
> Make sure the storage class you use supports volume expansion.

Check the storage class with following command:

```bash
kubectl get storageclass
```

If the `ALLOWVOLUMEEXPANSION` column is `true`, the storage class supports volume expansion.

To increase size of volume storage with the specified components in the cluster

```bash
kubectl apply -f examples/nebula/volumeexpand.yaml
```

### [Restart](restart.yaml)

Restart the specified components in the cluster

```bash
kubectl apply -f examples/nebula/restart.yaml
```

### [Stop](stop.yaml)

Stop the cluster and release all the pods of the cluster, but the storage will be reserved

```bash
kubectl apply -f examples/nebula/stop.yaml
```

### [Start](start.yaml)

Start the stopped cluster

```bash
kubectl apply -f examples/nebula/start.yaml
```

### Backup and restore

BR takes a full physical backup of the cluster through the graphd backup policy.
Configure an S3-compatible BackupRepo first. If you specify an endpoint, include
its scheme, for example `http://minio.minio:9000`. Restore to a **new** cluster
with the same topology as the source, including the number of storaged replicas
and the layout of their data directories.

#### Create a backup

Run `kubectl get backuppolicy -n demo` and check that `backupPolicyName` in
[backup.yaml](backup.yaml) matches the source cluster's graphd policy.

```bash
kubectl apply -f examples/nebula/backup.yaml
kubectl get backup -n demo nebula-cluster-br -o yaml
```

Wait for `Completed` and check that `status.totalSize` is nonzero.

#### Restore on KubeBlocks 1.2 and later

[restore.yaml](restore.yaml) assumes the Backup has a single `status.target`.
For this form, a nonempty `dataprotection.kubeblocks.io/source-target-name` in
`spec.restore.parameters` lets all three components prepare their logs volumes.
Without it, only graphd enters restore mode and the restore fails. If the Backup
uses `status.targets` instead, KubeBlocks matches the target by name even for a
one-entry list. The example's `nebula-full-cluster` value does not apply to that form.

```bash
kubectl apply -f examples/nebula/restore.yaml
kubectl get opsrequest -n demo nebula-br-restore
kubectl get cluster -n demo nebula-restored
```

Once the operation succeeds, connect to `nebula-restored`. Check that all
storaged hosts are `ONLINE` in `SHOW HOSTS` and compare the restored data with
the source at backup time.

#### Restore on KubeBlocks 1.0 and 1.1

Use the matching addon release. Copy the source Cluster manifest, keep its
topology, and set the following metadata **before** creating the new Cluster.
All three components must reference the same Backup.

```yaml
metadata:
  name: nebula-restored
  namespace: demo
  annotations:
    kubeblocks.io/restore-from-backup: |
      {
        "graphd":   {"name":"nebula-cluster-br","namespace":"demo","volumeRestorePolicy":"Parallel"},
        "metad":    {"name":"nebula-cluster-br","namespace":"demo","volumeRestorePolicy":"Parallel"},
        "storaged": {"name":"nebula-cluster-br","namespace":"demo","volumeRestorePolicy":"Parallel"}
      }
```

#### Recover from a failed restore

Inspect the postReady Job Pod logs and termination message. If metad is missing
from restore mode, check the parameter or annotation above and connectivity to
port 8999 on every target Pod. A late graphd Job can report this error after
storaged has already cleared the signals. Check the storaged Job and the
restored data before discarding the target.

If BR failed after stopping services, the target can remain in restore mode.
Keep the source cluster and Backup. Fix the reported problem, delete only the
failed target cluster and repeat the restore with a new request name.

### Delete

If you want to delete the cluster and all its resource, you can modify the termination policy and then delete the cluster

```bash
kubectl patch cluster -n demo nebula-cluster -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type="merge"

kubectl delete cluster -n demo nebula-cluster
```
