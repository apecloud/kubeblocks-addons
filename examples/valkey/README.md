# Valkey

Valkey is an open source, in-memory data store compatible with the Redis protocol. This example shows how to run Valkey with KubeBlocks.

## Features In KubeBlocks

### Lifecycle Management

| Topology | Horizontal scaling | Vertical scaling | Expand volume | Restart | Stop/Start | Configure | Expose | Switchover |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| standalone | Yes | Yes | Yes | Yes | Yes | Yes | Yes | N/A |
| replication | Yes | Yes | Yes | Yes | Yes | Yes | Yes | Yes |
| cluster | Yes | Yes | Yes | Yes | Yes | No | No | Yes, with 2+ Pods per shard |

Phase 1 of the cluster topology does not support `RebuildInstance`.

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

### Create a sharded Valkey Cluster

Use Valkey 9, a cluster-aware client with access to the Pod DNS names, and
KubeBlocks with [#10725](https://github.com/apecloud/kubeblocks/pull/10725)
for non-blocking shard removal. Pin `serviceVersion` explicitly. The example
uses `9.0.9`. You cannot downgrade from 9.2.x. Phase 1 has no sharded
backup or restore, so the backup-based rollback procedure above applies
only to standalone and replication deployments.

The example creates three shards with two Pods each. Each shard has one
primary and one replica. A single shared Secret supplies the default
account on all Pods, including new shards and replicas. Pod anti-affinity
is preferred, so a primary and its replica can share a node.
After a full restart, each Pod automatically refreshes peer addresses
for up to five minutes after the local engine answers `PING` with `PONG`.

```bash
kubectl apply -f examples/valkey/cluster-sharding.yaml
kubectl get cluster -n demo valkey-sharding
kubectl get pod -n demo -l app.kubernetes.io/instance=valkey-sharding -L kubeblocks.io/role
```

With Helm, set `mode=cluster` and choose 3–32 shards and 1–5 Pods per shard
(including the primary). A single Pod per shard provides no replica for
automatic failover or planned switchover.

```bash
helm dependency build addons-cluster/valkey
helm template valkey-sharding addons-cluster/valkey -n demo \
  --set mode=cluster,version=9.0.9,cluster.shards=3,cluster.replicas=2
```

#### Version selection and scaling

All 9.x versions remain selectable. We recommend **9.0.9, 9.1.5 or 9.2.2**
for their fixes to atomic slot migration (`CLUSTER MIGRATESLOTS`).
Upgrade older releases before scaling. Known issues in 9.0.0, 9.0.4 and
9.1.0 include loss of pending Stream consumer group entries
([#4973](https://github.com/valkey-io/valkey/issues/4973)), a primary crash
on retry after a snapshot fork failure
([#5359](https://github.com/valkey-io/valkey/issues/5359)) and unintended
key deletion during failover
([#5534](https://github.com/valkey-io/valkey/issues/5534)).
On 9.1.0, `MSETEX` updates can also be missed after the snapshot
([#4951](https://github.com/valkey-io/valkey/issues/4951)). Slot ownership
can change successfully even when data is missing.

- Run one topology change at a time. Do not scale during an upgrade.
  Scaling in drains the departing primary before removal. Provisioning and
  shard removal retry up to 20 times at five-second intervals, using current
  slot ownership. Allow memory for copy-on-write during snapshot creation.
- Before scaling in, check that the remaining shards have enough free
  memory for the incoming data. With `noeviction`, writes can fail at the
  memory limit.
- **Do not change the shard count back during scale-in.** If you do,
  confirm that the drained shard owns zero slots, scale in again to the
  original target, wait for that shard to be deleted, then scale out.
  This recovery procedure has not been verified in CT.
- If shard removal stalls at `remove-roster`, check `CLUSTER NODES`.
  Only after confirming that the unknown node has failed, owns zero slots
  and no longer belongs to the cluster, run `CLUSTER FORGET <id>` on
  every remaining node.
- If you cancel replica scale-out, delete the PVC and recreate the same
  ordinal, the new Pod may hit `join-stale`. Check `CLUSTER NODES` on every
  remaining Pod. For each reported ID, verify that it differs from the new
  Pod's ID, is unreachable (`fail` or `disconnected`), owns zero slots, has
  no migration markers and has no replicas pointing to it. Only then run
  `CLUSTER FORGET <id>` on all remaining nodes in quick succession within
  the 60-second ban window. Recheck `CLUSTER NODES` on each node and repeat
  if gossip restores the record. The next retry will join the new replica.
- During takeover a crash or partition can let the source resume writes
  before the target's ownership announcement arrives. Those writes can be
  lost. Check engine logs for `Write loss risk!`.
- Takeover does not wait for replica acknowledgement or an AOF fsync.
  Scale-out moves slots before attaching replicas. Until the first replica
  finishes syncing, the new primary holds the only copy of the migrated
  data. A crash can lose even pre-existing keys that have yet to reach
  durable storage. Wait for replicas to sync before the next change.
  A single-Pod shard always has only one copy.
- Sustained writes can keep a job in `waiting-to-pause` and cause repeated
  `progress` responses until the OpsRequest times out. Reduce writes to
  the affected slots and retry.
- Legacy importing or migrating slot markers (`[...]`) stop the action
  with `manual-migration`. Inspect the cluster and run
  `valkey-cli --cluster fix <host>:<port>` to clear them before retrying.
- Leave slot placement to the lifecycle actions. Manual rebalancing can
  block the join queue if an existing primary owns fewer slots than its
  balanced share. Restore a balanced distribution before retrying.
- The controller uses the slot owner's config epoch to reject stale role
  reports. If manual reparenting to a lower epoch leaves a stale label,
  recreate the affected Pod after verifying the shard's slot owner.
- Only in-cluster access and the initial default account are supported.
  Online password rotation, additional accounts, custom Secrets, TLS,
  NodePort, LoadBalancer, the metrics exporter and online reconfiguration
  are outside Phase 1. Without TLS, use a NetworkPolicy to restrict port
  6379 to trusted clients and cluster Pods, and port 16379 to cluster Pods.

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
