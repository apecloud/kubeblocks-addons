# Minio

Minio is a high performance open source relational database management system that is widely used for web and application servers

## Features In KubeBlocks

### Lifecycle Management

| Horizontal<br/>scaling | Vertical <br/>scaling | Expand<br/>volume | Restart   | Stop/Start | Configure | Expose | Switchover |
|------------------------|-----------------------|-------------------|-----------|------------|-----------|--------|------------|
| Scale Out              | Yes                   | No                | Yes       | Yes        | No        | Yes    | N/A       |

### Versions

| Versions |
|----------|
| 2024-06-29T01-20-47Z |

## Prerequisites

- Kubernetes cluster >= v1.21
- `kubectl` installed, refer to [K8s Install Tools](https://kubernetes.io/docs/tasks/tools/)
- Helm, refer to [Installing Helm](https://helm.sh/docs/intro/install/)
- KubeBlocks >= 1.2.0 installed and running, refer to [Install Kubeblocks](../docs/prerequisites.md)
- Minio Addon Enabled, refer to [Install Addons](../docs/install-addon.md)
- Create K8s Namespace `demo`, to keep resources created in this tutorial isolated:

  ```bash
  kubectl create ns demo
  ```

## Addon upgrades

Starting with 1.2.0-alpha.1, the chart targets KubeBlocks 1.2 and later and
uses `passwordConfig` for the root account. The compatibility annotation applies
to the whole addon. Upgrade KubeBlocks before installing this chart on older
clusters, even if the CRD already supports this field. The addon controller
also admits KubeBlocks 1.2 prereleases under the `>=1.2.0` constraint.

Chart 1.2.0-alpha.2 creates `minio-1.2.0-alpha.2` with
`spec.runtime.enableServiceLinks: false` because `spec.runtime` is immutable.
Helm retains `minio-1.2.0-alpha.0` and `minio-1.2.0-alpha.1` by default through
their `helm.sh/resource-policy: keep` annotations. The ComponentVersion remains
compatible with all three definitions.

KubeBlocks stores the full `componentDef` name in the Cluster spec. Upgrading
the addon alone does not migrate existing Clusters or rotate root credentials.
Setting `componentDef: minio-1.2.0-alpha.2` switches to the new definition and
recreates Pods in a rolling update. Reapplying the prefix `componentDef: minio`
via GitOps, `kubectl apply`, or `helm upgrade` triggers the same switch. To
defer migration, pin the current full name in the Cluster manifest before
reapplying it (for example, `componentDef: minio-1.2.0-alpha.1`).

Plan a maintenance window for multi-replica clusters where Kubernetes injected
`MINIO_*` service-link variables into the old Pods. While old and new Pods
coexist, MinIO's environment consistency check can fail. If this happens,
run [Stop](#stop) then [Start](#start) on the entire cluster or delete all
remaining old Pods together so every replica starts without the injected
variables.

## Examples

### Create

Create a minio cluster with two replicas:

```yaml
# cat examples/minio/cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: minio-cluster
  namespace: demo
spec:
  # Specifies the behavior when a Cluster is deleted.
  # Valid options are: [DoNotTerminate, Delete, WipeOut] (`Halt` is deprecated since KB 0.9)
  # - `DoNotTerminate`: Prevents deletion of the Cluster. This policy ensures that all resources remain intact.
  # - `Delete`: Extends the `Halt` policy by also removing PVCs, leading to a thorough cleanup while removing all persistent data.
  # - `WipeOut`: An aggressive policy that deletes all Cluster resources, including volume snapshots and backups in external storage. This results in complete data removal and should be used cautiously, primarily in non-production environments to avoid irreversible data loss.
  terminationPolicy: Delete
  componentSpecs:
    - componentDef: minio
      name: minio
      # for dev/test, set replicas to 2
      # for prod , MinIO clusters must be configured with at least 4 replicas
      # and the number of nodes must also be a multiple of 2 (e.g., 4, 6, 8, 12, etc.)
      # to maintain balanced erasure coding.
      replicas: 2
      # following is an simple example of schedulingPolicy
      # which requires pods from the same component `minio` cannot be scheduled to the same node
      # --- start of example
      # schedulingPolicy:
      #   affinity:
      #     podAntiAffinity:
      #       preferredDuringSchedulingIgnoredDuringExecution:
      #         - podAffinityTerm:
      #             labelSelector:
      #               matchLabels:
      #                 app.kubernetes.io/instance: minio-cluster
      #                 apps.kubeblocks.io/component-name: minio
      #             topologyKey: kubernetes.io/hostname
      #           weight: 100
      #       requiredDuringSchedulingIgnoredDuringExecution:
      #         - labelSelector:
      #             matchLabels:
      #               app.kubernetes.io/instance: minio-cluster
      #               apps.kubeblocks.io/component-name: minio
      #           topologyKey: kubernetes.io/hostname
      # --- end of example
      env:
        # MINIO_BUCKETS is a comma-separated list of bucket names that will be automatically
        # created during MinIO initialization. Example: "data,backup,logs"
        - name: MINIO_BUCKETS
          value:
      resources:
        limits:
          cpu: "1"
          memory: "1Gi"
        requests:
          cpu: "1"
          memory: "1Gi"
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
kubectl apply -f examples/minio/cluster.yaml
```

To visit the dashboard of minio, you can use the following command.

1. poforward the frontend service to access the minio cluster

```bash
kubectl port-forward svc/minio-cluster-frontend 9001:9001
```

2. Visit the dashboard of minio

```bash
open http://localhost:9001
```

3. Login the dashboard of minio

Credentials can be found in the secret `minio-cluster-minio-account-root` in the namespace where the minio cluster is deployed.

```bash
kubectl get secret -n demo minio-cluster-minio-account-root -o jsonpath="{.data.password}" | base64 --decode
kubectl get secret -n demo minio-cluster-minio-account-root -o jsonpath="{.data.username}" | base64 --decode
```

### Horizontal scaling

#### Scale-out

Horizontal scaling out MinIO cluster by adding TWO more replica:

> [!NOTE]
> MinIO clusters must be configured with at least 2 replicas
> And the number of replicas must also be a multiple of 2 (e.g., 4, 6, 8, 12, etc.) to maintain balanced erasure coding.

```yaml
# cat examples/minio/scale-out.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-scale-out
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  type: HorizontalScaling
  # Lists HorizontalScaling objects, each specifying scaling requirements for a Component, including desired total replica counts, configurations for new instances, modifications for existing instances, and instance downscaling options
  horizontalScaling:
    # Specifies the name of the Component.
  - componentName: minio
    # Specifies the replica changes for scaling in components
    scaleOut:
      # Specifies the replica changes for the component.
      # add one more replica to current component
      replicaChanges: 2
```

```bash
kubectl apply -f examples/minio/scale-out.yaml
```

New replicas start with `MemberJoined=false`. Expect `notready` while the
local MinIO object layer is initializing. The role changes to `readwrite` only
when `mc admin info local --json` succeeds and `info.mode` is `online`.

Each Pod starts with a local pool list derived from the committed replica
history (`MINIO_REPLICAS_HISTORY`) and the requested replica count. After
initial cluster creation, only `memberJoin` extends the shared history.
It can confirm membership immediately only if the Pod's ordinal falls within
its local topology and the local pool list matches a prefix of the committed
history. A Pod outside its local topology cannot join. To add a new pool,
`memberJoin` must first verify that the local MinIO server is online and then
commit the expanded topology. A server appearing in the server list only
means it was configured.

When checking the logs of the new replicas, for example, minio-cluster-minio-2:

```bash
kubectl logs minio-cluster-minio-2 -c minio
```

You will see the following log:

```bash
Error: grid: http://minio-cluster-minio-2.minio-cluster-minio-headless.demo.svc.cluster.local:9000 re-connecting to ws://minio-cluster-minio-0.minio-cluster-minio-headless.demo.svc.cluster.local:9000/minio/grid/v1: connection rejected: unknown incoming host: http://minio-cluster-minio-2.minio-cluster-minio-headless.demo.svc.cluster.local:9000 (*errors.errorString) Sleeping 1.119s (3) (*fmt.wrapError)
```

#### Option1: Force a STOP-START to make sure the new replicas are running correctly

Before changing the target of a pending scale-out, verify that **none** of
the data disks on the Pods added by the previous request has
`/data/.minio.sys/format.json`. If any disk has this file, complete the
original scale-out before requesting a new target.

**For successive scale-outs, restart every Pod**, including the Pods added by
the previous request. For example, if an expansion from 4 to 8 has not
committed, the new disks are unformatted and the target changes to 12, all
Pods must start with `[4,12]`.

1. Force a STOP request to stop the cluster

```bash
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-force-stop
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  force: true # to force restart the minio-cluster even the cluster is Updating
  type: Stop
```

When the cluster is stopped, the new replicas will be stopped correctly and the scale-out OpsRequest `minio-scale-out`  goes `aborted`.

2. Force a START request to start the cluster

```bash
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-force-start
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  force: true # to force restart the minio-cluster even the cluster is Updating
  type: Start
```

After STOP-START, the new replicas will be running correctly.

#### Option 2: Restart Existing replicas only

For a single scale-out, restart the old replicas together once all new Pods have started.

```bash
kubectl delete pod -n demo minio-cluster-minio-{0..1}
```

#### Cancel a pending scale-out

Cancellation rolls back a pending request before the new pool forms. MinIO
does not support removing a committed pool. KubeBlocks can still delete new
Pods before it records all successful joins, even after a pool has formed.
**Cancel only if all three checks pass.** Otherwise, fix the problem and
complete the scale-out.

1. Read the committed history. It must be valid and must exclude the target
   replica count (4 in the example).

   ```bash
   kubectl -n demo get configmap minio-cluster-minio-minio-configuration \
     -o jsonpath='{.data.MINIO_REPLICAS_HISTORY}'
   ```

2. Verify that **none** of the new data disks has `/data/.minio.sys/format.json`.
   A single marker means a pool has formed, even if every Pod has since
   restarted and reports `initializing`. Check each bound disk (Pods 2 and 3 here).
   List `/data` first. If it contains `.minio.sys`, list that directory too.

   ```bash
   kubectl -n demo exec minio-cluster-minio-2 -c minio -- ls -la /data
   # Run only if the first listing shows .minio.sys
   kubectl -n demo exec minio-cluster-minio-2 -c minio -- ls -la /data/.minio.sys
   ```

   This check passes only if each required command exits with status 0 and
   the listings confirm that `.minio.sys` is absent or contains no `format.json`.
   An exec or permission error cannot establish absence.

3. Check the **data PVC** of each new Pod with `kubectl -n demo get pvc`.
   A missing or not-yet-bound claim counts as unused. For every `Bound` claim
   you must be able to inspect the disk in step 2. **Do not cancel** if a
   Pod with a bound claim is inaccessible, even if the Pod is Pending.
   Pod restart counts cannot tell you whether the disk was used.

Do not edit or patch `Cluster.spec.componentSpecs[].replicas` to reduce the
replica count while scale-out is pending. If you must roll back directly,
first pass all three checks above because `scaleIn` also skips `memberLeave`
and deletes new Pods with `MemberJoined=false`.

Cancel immediately after checking. Do not restart any Pod between checking
and cancellation. A pool could still form before cancellation takes effect.

```bash
kubectl -n demo patch opsrequest minio-scale-out --type merge -p '{"spec":{"cancel":true}}'
```

Wait for `Cancelled` and the original replica count. Restart any old Pods
that already started with the expanded topology. On each restarted Pod,
verify that `/minio-config/MINIO_REPLICAS_HISTORY` matches the committed
history from step 1. If stale `envFrom` values caused init to generate a
larger topology, wait for the replica count to sync, then delete that Pod
again and verify the file on its replacement.

Consider `whenScaled: Retain` for production data PVCs.

### RebuildInstance

MinIO supports **only `inPlace: true`**. This preserves the Pod name and pool
membership. Without `backupName`, KubeBlocks provisions a fresh PVC from the
template and MinIO heals the data in the background.

#### Move an instance off a node

1. Run `kubectl cordon <source-node>`. Move one instance at a time.
2. **Before every rebuild, including the first**, check the target erasure
   set with the commands below. No other drive in that set may be offline,
   healing or have a failed repair. Confirm that taking the target offline
   leaves enough drives for quorum within the set's erasure tolerance. Stop
   if you cannot confirm this, even when using `force`.
3. Submit an in-place request for the Pod. Set `instances[].targetNodeName`
   to choose a destination or omit it to let the scheduler choose. Include
   `spec.force: true` if the Pod is still available.

   ```yaml
   apiVersion: operations.kubeblocks.io/v1alpha1
   kind: OpsRequest
   metadata:
     name: minio-rebuild-0
     namespace: demo
   spec:
     clusterName: minio-cluster
     type: RebuildInstance
     force: true
     rebuildFrom:
       - componentName: minio
         inPlace: true
         instances:
           - name: minio-cluster-minio-0
             targetNodeName: destination-node
   ```

4. After the request completes, check the replacement drive before moving
   another instance. It must be online (`state: ok`), no longer healing,
   and have `finished: true` and **`failed: 0`** for this rebuild. Match the
   endpoint and start time. If the repair record is missing or ambiguous,
   stop and investigate. Resolve any failures and repeat the repair before
   continuing. MinIO can finish after exhausting retries with failed objects.

Use an authenticated `mc` alias (`local` here) and `jq`. These commands were
checked with `mc RELEASE.2025-08-13T08-35-41Z` from the default MinIO
2025.10.15 image. Group drives by both `pool_index` and `set_index`.

```bash
mc admin info local
mc admin info local --json | jq -c '
  .info.servers[].drives[] |
  {pool_index, set_index, endpoint, state, healing,
   started: .heal_info.started, finished: .heal_info.finished,
   failed: .heal_info.items_failed}'
```

A missing `healing` flag by itself does not prove recovery. The `mc admin heal`
summary can omit completed repairs. Check the per-drive counters above.

#### Recover from an accidental non-in-place request

`inPlace: false` introduces a new Pod name outside the fixed pool topology.
A single replacement can stall waiting for the new Pod or trying to remove
the old one. **Never batch non-in-place rebuilds**. The additional Pods
could form a new pool. RebuildInstance does not support cancellation.

For a stalled single replacement, first use the scale-out checks above to
confirm no new pool formed. Inspect the OpsRequest's `status.lastConfiguration`
and the Cluster's `spec.componentSpecs`. Restore `replicas`, `offlineInstances`
and `instances` together in **one patch**. Use the saved `instanceTemplates`
for `instances`, including the original replica counts of any named templates.

The example assumes component `minio` at index 0. Replace `mistaken-rebuild`
with the actual request name and verify the saved configuration first.

```bash
patch=$(kubectl -n demo get opsrequest mistaken-rebuild -o json | jq -ce '
  select(.spec.clusterName == "minio-cluster") |
  .status.lastConfiguration.components.minio | select(.replicas != null) |
  [
    {op:"test", path:"/spec/componentSpecs/0/name", value:"minio"},
    {op:"add", path:"/spec/componentSpecs/0/replicas", value:.replicas},
    {op:"add", path:"/spec/componentSpecs/0/offlineInstances", value:(.offlineInstances // [])},
    {op:"add", path:"/spec/componentSpecs/0/instances", value:(.instanceTemplates // [])}
  ]') && kubectl -n demo patch cluster minio-cluster --type json -p "$patch"
```

Wait for the OpsRequest to become `Failed` and for the controller to remove
the unjoined Pod. Then delete any old Pods that restarted during the operation
so they come back with the restored topology.

### Vertical scaling

Vertical scaling up or down specified components requests and limits cpu or memory resource in the cluster

```yaml
# cat examples/minio/verticalscale.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-verticalscaling
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  type: VerticalScaling
  # Lists VerticalScaling objects, each specifying a component and its desired compute resources for vertical scaling.
  verticalScaling:
  - componentName: minio
    # VerticalScaling refers to the process of adjusting the compute resources (e.g., CPU, memory) allocated to a Component. It defines the parameters required for the operation.
    requests:
      cpu: '1'
      memory: 1Gi
    limits:
      cpu: '1'
      memory: 1Gi

```

```bash
kubectl apply -f examples/minio/verticalscale.yaml
```

### Restart

Restart the specified components in the cluster

```yaml
# cat examples/minio/restart.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-restart
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  type: Restart
  # Lists Components to be restarted. ComponentOps specifies the Component to be operated on.
  restart:
    # Specifies the name of the Component.
  - componentName: minio
```

```bash
kubectl apply -f examples/minio/restart.yaml
```

### Stop

Stop the cluster and release all the pods of the cluster, but the storage will be reserved

```yaml
# cat examples/minio/stop.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-stop
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  force: true
  type: Stop

```

```bash
kubectl apply -f examples/minio/stop.yaml
```

### Start

Start the stopped cluster

```yaml
# cat examples/minio/start.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: minio-start
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: minio-cluster
  type: Start

```

```bash
kubectl apply -f examples/minio/start.yaml
```

### Delete

If you want to delete the cluster and all its resource, you can modify the termination policy and then delete the cluster

```bash
kubectl patch cluster -n demo minio-cluster -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type="merge"

kubectl delete cluster -n demo minio-cluster
```
