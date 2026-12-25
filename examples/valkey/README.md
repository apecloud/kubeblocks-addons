# Valkey

Valkey is an open source, in-memory data store compatible with the Redis protocol. This example shows how to run Valkey with KubeBlocks.

## Features In KubeBlocks

### Lifecycle Management

| Topology | Horizontal scaling | Vertical scaling | Expand volume | Restart | Stop/Start | Configure | Expose | Switchover |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| standalone | Yes | Yes | Yes | Yes | Yes | Yes | Yes | N/A |
| replication | Yes | Yes | Yes | Yes | Yes | Yes | Yes | Yes |

### Backup and Restore

| Feature | Method | Description |
| --- | --- | --- |
| Full backup | datafile | Runs Valkey physical backup with BGSAVE and uploads the data archive through DataProtection. |
| Volume snapshot | volume-snapshot | Uses CSI snapshots when the environment provides VolumeSnapshot capability. |

### Versions

| Major Version | Supported service versions |
| --- | --- |
| 8.x | 8.0.0, 8.0.1, 8.0.9, 8.1.0, 8.1.3, 8.1.8 |
| 9.x | 9.0.0, 9.0.4, 9.0.9, 9.1.0, 9.1.5, 9.2.2 |

> **Pin `serviceVersion` explicitly.** If you omit it when creating a 9.x cluster, KubeBlocks selects the highest compatible release, currently 9.2.2. You cannot downgrade from 9.2.x to 9.0.x or 9.1.x.
>
> **Back up before upgrading to 9.2.x.** All 9.x releases share the same `valkey-9` compatibility rule, so the control plane does not block a downgrade `OpsRequest`. With the default `rdb-version-check strict` setting, 9.0.x and 9.1.x fail at startup when loading RDB v81 files written by 9.2.x. To roll back, restore a pre-upgrade backup. Restore 9.2.x backups only to Valkey 9.2 or later.
>
> For 9.1 deployments, use 9.1.5. Avoid upgrading to 9.1.0 because of a listpack compatibility bug ([issue #4818](https://github.com/valkey-io/valkey/issues/4818), [fix #4819](https://github.com/valkey-io/valkey/pull/4819)).

## Prerequisites

- Kubernetes cluster with KubeBlocks installed.
- Valkey addon installed.
- Namespace `demo` created:

```bash
kubectl create ns demo
```

## Examples

### Create a replication cluster

```bash
kubectl apply -f examples/valkey/cluster.yaml
kubectl get cluster -n demo valkey-replication
kubectl get pod -n demo -l app.kubernetes.io/instance=valkey-replication -L kubeblocks.io/role
```

The cluster contains one Valkey data component and one Valkey Sentinel component. Replication examples use major-specific topologies such as `replication-9` or `replication-8` so data and Sentinel resolve to the same Valkey major. The data component starts with one primary and two secondaries; Sentinel provides failover and targeted switchover.

To create an 8.x replication cluster:

```bash
kubectl apply -f examples/valkey/cluster-valkey8.yaml
```

### Create a standalone cluster

```bash
kubectl apply -f examples/valkey/cluster-standalone.yaml
```

### Create a TLS cluster

```bash
kubectl apply -f examples/valkey/cluster-tls.yaml
```

### Configure dynamic parameters

```bash
kubectl apply -f examples/valkey/configure.yaml
kubectl describe ops -n demo valkey-reconfiguring
```

### Backup and restore

Create a BackupRepo first, then create a datafile backup:

```bash
kubectl apply -f examples/valkey/backuprepo.yaml
kubectl apply -f examples/valkey/backup.yaml
```

After the backup is completed, update the backup name in `restore.yaml`, then run:

```bash
kubectl apply -f examples/valkey/restore.yaml
```

### Switchover

Automatic candidate selection:

```bash
kubectl apply -f examples/valkey/switchover.yaml
```

Specified candidate:

```bash
kubectl apply -f examples/valkey/switchover-specified-instance.yaml
```

### Day-2 operations

```bash
kubectl apply -f examples/valkey/scale-out.yaml
kubectl apply -f examples/valkey/scale-in.yaml
kubectl apply -f examples/valkey/verticalscale.yaml
kubectl apply -f examples/valkey/volumeexpand.yaml
kubectl apply -f examples/valkey/restart.yaml
kubectl apply -f examples/valkey/stop.yaml
kubectl apply -f examples/valkey/start.yaml
kubectl apply -f examples/valkey/expose-enable.yaml
kubectl apply -f examples/valkey/expose-disable.yaml
```

### Render the cluster chart

```bash
helm template valkey addons-cluster/valkey -n demo
helm template vstandalone addons-cluster/valkey -n demo --set mode=standalone
helm template vtls addons-cluster/valkey -n demo --set tlsEnable=true
```
