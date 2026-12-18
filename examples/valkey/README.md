# Valkey

Valkey is an open source, in-memory data store compatible with the Redis protocol. This example shows how to run Valkey with KubeBlocks.

## Features In KubeBlocks

### Lifecycle Management

| Topology | Horizontal scaling | Vertical scaling | Expand volume | Restart | Stop/Start | Configure | Expose | Switchover |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| standalone | Yes | Yes | Yes | Yes | Yes | Yes | Yes | N/A |
| replication | Yes | Yes | Yes | Yes | Yes | Yes | Yes | Yes |

### Backup and Restore

The backup methods below apply to standalone and replication only. Phase 1 of the sharded topology has no backup or restore support.

| Feature | Method | Description |
| --- | --- | --- |
| Full backup | datafile | Runs Valkey physical backup with BGSAVE and uploads the data archive through DataProtection. |
| Volume snapshot | volume-snapshot | Uses CSI snapshots when the environment provides VolumeSnapshot capability. |

### Versions

| Major Version | Supported service versions |
| --- | --- |
| 8.x | 8.0.0, 8.0.1, 8.0.9, 8.1.0, 8.1.3, 8.1.8 |
| 9.x | 9.0.0, 9.0.4, 9.1.0 |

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

### Create a sharded Valkey Cluster

Use Valkey 9 and a cluster-aware client with access to the Pod DNS names.
The example creates three shards with two Pods each. Each shard has one
primary and one replica. A single shared Secret supplies the default
account on all Pods, including new shards and replicas.

```bash
kubectl apply -f examples/valkey/cluster-sharding.yaml
kubectl get cluster -n demo valkey-sharding
kubectl get pod -n demo -l app.kubernetes.io/instance=valkey-sharding -L kubeblocks.io/role
```

With Helm, set `mode=cluster` and choose 3–32 shards and 1–5 Pods per shard
(including the primary). A single Pod per shard provides no replica for
automatic failover or planned switchover.

```bash
helm template valkey-sharding addons-cluster/valkey -n demo \
  --set mode=cluster,cluster.shards=3,cluster.replicas=2
```

- Wait for each topology change to complete before starting the next OpsRequest.
  Scaling out automatically moves slots to the new primary before attaching
  its replicas. Scaling in drains the departing shard before removal.
  Large datasets can take several attempts. Provisioning and shard removal
  retry up to 20 times at five-second intervals, resuming from engine state.
- Leave slot placement to the lifecycle actions. Manual rebalancing can
  block the join queue if an existing primary owns fewer slots than its
  balanced share. Restore a balanced distribution before retrying.
- The controller uses the slot owner's config epoch to reject stale role
  reports. If manual reparenting to a lower epoch leaves a stale label,
  recreate the affected Pod after verifying the shard's slot owner.
- Only in-cluster access and the initial default account are supported.
  Online password rotation, additional accounts, custom Secrets, TLS,
  NodePort, LoadBalancer, the metrics exporter and online reconfiguration
  are outside Phase 1.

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
