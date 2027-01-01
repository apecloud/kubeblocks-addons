# RabbitMQ

RabbitMQ is an open-source and lightweight message broker which supports multiple messaging protocols.

## Features In KubeBlocks

### Lifecycle Management

|   Topology       | Horizontal<br/>scaling | Vertical <br/>scaling | Expand<br/>volume | Restart   | Stop/Start | Configure | Expose | Switchover |
|------------------|------------------------|-----------------------|-------------------|-----------|------------|-----------|--------|------------|
| cluster     | Yes                    | Yes                   | Yes              | Yes       | Yes        | No       | Yes    | N/A     |

### Versions

| Major Versions | Description |
|---------------|-------------|
| 3.8 | 3.8.34|
| 3.9 | 3.9.29|
| 3.10 | 3.10.25|
| 3.11 | 3.11.28|
| 3.12 | 3.12.14|
| 3.13 | 3.13.7|
| 4.0 | 4.0.9|
| 4.1 | 4.1.6|
| 4.2 | 4.2.1|
| 4.3 | 4.3.1|

## Known issues

### RabbitMQ 3.9.29: a node may hang after a network partition heals

- **Symptom**: After a network partition isolates a minority node and the partition heals, that node never rejoins the cluster: AMQP port 5672 refuses connections (`connection refused`) and the node is not listed as running in `rabbitmqctl cluster_status` on the other nodes. The container restart count stays `0`. Because this addon defines only a startup probe on the `rabbitmq` container (no readiness or liveness probe), the Pod may still be shown as Ready, so check port 5672 and `cluster_status` instead of the Pod status. The file log `/var/lib/rabbitmq/log/rabbit.log` inside the container stops right after `Global hang workaround: global state on ... seems broken` and two `The global_name_server received an unexpected message` warnings for `{nodedown,...}` and `{nodeup,...}`. These lines are not visible in `kubectl logs` because console logging is disabled.
- **Trigger**: With `cluster_partition_handling = pause_minority` (the addon default), the minority node stops the `rabbit` application and restarts it in the same Erlang VM once the majority is reachable again. In our chaos tests (90s partition of one node in a 3-node cluster), 4 of 5 runs on 3.9.29 hung. Other events that make nodes reconnect, such as rolling restarts, may also trigger it (not verified).
- **Root cause**: The official 3.9.29 image runs on Erlang/OTP 25.3. During the restart RabbitMQ calls `global:sync()` without a timeout. The 3.9.x "global hang workaround" sends `{nodedown, Node}` / `{nodeup, Node}` messages that OTP 25.1+ no longer handles, so `global:sync()` never returns. The upstream fix ([rabbitmq/rabbitmq-server#6046](https://github.com/rabbitmq/rabbitmq-server/pull/6046)) was backported to 3.10.x but not to 3.9.x. The addon defines no liveness probe, so the kubelet does not restart the container.
- **Recovery**: Delete the stuck Pod, for example `kubectl delete pod <cluster-name>-rabbitmq-0 -n <namespace>`. In our tests the recreated node rejoined and the cluster was back to 3 running nodes with no alarms or partitions about 3 to 4 minutes after the deletion. The issue can happen again on the next partition.
- **Recommendation**: Use RabbitMQ 3.10 or later (3.13.7 recommended) for new clusters.

### RabbitMQ 3.8–3.10: the surviving node may fail to restart after quorum loss

- **Affected versions**: RabbitMQ 3.8, 3.9 and 3.10 are all end of life (EOL) and have no upstream fix for this issue.
- **Symptom**: The surviving node logs `BOOT FAILED` in `/var/lib/rabbitmq/log/rabbit.log` inside the `rabbitmq` container. During database sync, we saw `do_sync_feature_flags_with_node` with `{badmap, undefined}` on 3.8.34, 3.9.29 and 3.10.25. In a separate run on 3.9.29, the prelaunch compatibility check failed with `incompatible_feature_flags` without a `badmap` error. The addon configures only a `startupProbe` on this container (no readiness or liveness probe), so the Pod may still appear Ready. Check the running nodes in `rabbitmqctl cluster_status` on a peer, test AMQP port 5672 on the surviving node and inspect its file log.
- **Trigger**: In our tests, we deleted two Pods at once in a three-node cluster. With `cluster_partition_handling = pause_minority` (the default), the surviving node stopped the `rabbit` application and tried to restart it as its peers returned.
- **Root cause**: Both failures involved v1 feature flag checks. The surviving node may have contacted a peer before its feature flag registry was ready. After the restart failed, `rabbit_node_monitor` did not retry automatically, and the node remained unavailable for the rest of the observation period. Upstream [#8477](https://github.com/rabbitmq/rabbitmq-server/pull/8477) added a `rabbit:is_running` filter to the v2 sync path, backported to 3.11.19 ([#8487](https://github.com/rabbitmq/rabbitmq-server/pull/8487)) and 3.12.1 ([#8479](https://github.com/rabbitmq/rabbitmq-server/pull/8479)). RabbitMQ requires `feature_flags_v2` starting with 3.12.0.
- **Recovery**: First confirm that both other nodes are back online, the cluster has quorum and queue replicas are intact. Only then consider deleting the surviving Pod to let Kubernetes recreate it. We have not verified this recovery end to end.
- **Recommendation**: Use a supported RabbitMQ release and restart one Pod at a time to maintain quorum.

### RabbitMQ 3.11.28: a node may hang during `pause_minority` recovery on a cold start

- **Symptom**: One node logs `BOOT FAILED` with `noproc` for `worker_pool`. The Erlang VM stays up and the container restart count stays `0`, but AMQP port 5672 refuses connections. The community addon defines only a `startupProbe` on the `rabbitmq` container (no `readinessProbe` or `livenessProbe`), so the Pod may still appear Ready. Check port 5672 and run `rabbitmqctl cluster_status` on a healthy node.
- **Trigger**: We reproduced this during the initial startup of a 3-node cluster with `podManagementPolicy: Parallel` on RabbitMQ 3.11.28 in the enterprise addon. We did not test the community addon separately. The first node started on its own. When the other two failed their startup probes and restarted, the first node entered `pause_minority`. The restarted nodes formed a cluster with a different internal cluster ID.
- **Root cause**: The first node enabled `listener_records_in_ets`, which dropped the `rabbit_listener` table. A joining node timed out waiting for that table. We infer that it missed feature flag synchronization because the first node was not yet ready. Debug logging was off, so we could not confirm this race. During recovery, the first node tried to enable `direct_exchange_routing_v2` on a restarting peer before its `worker_pool` started. The `rabbit` application failed to restart.
- **Recovery**: Deleting the stuck Pod alone may leave a cluster ID mismatch on its PVC (unverified). For an empty cluster, consider recreating it. **Before clearing any data, confirm that the healthy nodes have quorum and that no queues or messages will be lost.** To rebuild the stuck node, keep it stopped while clearing only its local Mnesia data on its PVC, then have it rejoin as a new node. We have not verified either recovery procedure end to end in CT.
- **Recommendation**: RabbitMQ 3.11 has reached end of life. Use a supported RabbitMQ release for new clusters.

### RabbitMQ with Mnesia: a node may restart repeatedly during scale-out

- **Affected versions**: This issue only affects clusters using Mnesia, the default in RabbitMQ 3.8 through 4.1. Clusters upgraded to 4.2 that still use Mnesia are also at risk. New 4.2 clusters use Khepri by default and are unaffected. RabbitMQ 4.3 and later no longer support Mnesia.
- **Symptom**: On each restart, the node logs `FATAL Failed to merge schema: {aborted, {combine_error, schema, Nodes}}` with one node listed twice in `Nodes`, then exits about 10 seconds later. The Pod never becomes Ready.
- **Trigger**: In our tests, this happened when an existing Pod was deleted while new nodes were joining on 3.11.28 and 3.12.14. On 4.1.6, scaling from 3 to 5 nodes triggered it even without fault injection.
- **Root cause**: `{combine_error, schema, Nodes}` comes only from Mnesia. Mnesia rejects a merged schema that lists a node twice. The Erlang/OTP 25.3 and 27.3 source strongly suggests that `mnesia_schema:change_storage_type/3` added the joining node to `disc_copies` without removing it from `ram_copies`. We could not confirm this step at runtime because the diagnostics lacked `/MnesiaCore*` and the first boot log.
- **Workaround and manual recovery**: To reduce the risk, add one node at a time and wait for it to join before adding the next. Avoid restarting existing Pods during scale-out. Deleting the affected Pod alone will not break the restart loop because it reuses the same PVC. **Before removing a node or clearing any PVC, confirm that the remaining healthy nodes have quorum and that no queues or messages will be lost.** Keep the affected node stopped. If it is still a cluster member, run `rabbitmqctl forget_cluster_node <affected-node>` on a healthy node. Clear only the affected node's local Mnesia data on its PVC, then have it rejoin as a new node. We have not verified this recovery end to end in CT.
- **Recommendation**: Use Khepri for new clusters. For existing Mnesia clusters, plan a migration to Khepri before upgrading to RabbitMQ 4.3.

## Prerequisites

- Kubernetes cluster >= v1.21
- `kubectl` installed, refer to [K8s Install Tools](https://kubernetes.io/docs/tasks/tools/)
- Helm, refer to [Installing Helm](https://helm.sh/docs/intro/install/)
- KubeBlocks >= 1.2.0 installed and running, refer to [Install Kubeblocks](../docs/prerequisites.md)
- RabbitMQ Addon Enabled, refer to [Install Addons](../docs/install-addon.md)
- Create K8s Namespace `demo`, to keep resources created in this tutorial isolated:

  ```bash
  kubectl create ns demo
  ```

## Addon compatibility and upgrades

Chart 1.2.0-alpha.1 targets KubeBlocks 1.2 and later, as declared by its
`addon.kubeblocks.io/kubeblocks-version: ">=1.2.0"` annotation. This constraint
describes support for the whole addon, not just the availability of a password
field. The addon controller also admits KubeBlocks 1.2 prereleases under this
constraint. Upgrade KubeBlocks before installing this chart on older clusters.

The root account uses `passwordConfig` to generate a 16-character password with
8 digits, no symbols, and mixed-case letters. The deprecated
`passwordGenerationPolicy` field is no longer emitted.

This field correction keeps both chart versions at 1.2.0-alpha.1 and retains the
`rabbitmq-1.2.0-alpha.1` ComponentDefinition name. It does not create a new
definition for migrating existing Components. If that definition already exists
with the old account schema, this correction does not provide an in-place
upgrade path for its immutable system accounts. The definition retains its
`helm.sh/resource-policy: keep` annotation; existing account Secrets are not
repaired and running RabbitMQ credentials are not rotated by this change.

## Examples

### Create

Create a rabbitmq cluster with 3 replicas:

```yaml
# cat examples/rabbitmq/cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: rabbitmq-cluster
  namespace: demo
spec:
  # Specifies the behavior when a Cluster is deleted.
  # - `DoNotTerminate`: Prevents deletion of the Cluster. This policy ensures that all resources remain intact.
  # - `Delete`: Extends the `Halt` policy by also removing PVCs, leading to a thorough cleanup while removing all persistent data.
  # - `WipeOut`: An aggressive policy that deletes all Cluster resources, including volume snapshots and backups in external storage. This results in complete data removal and should be used cautiously, primarily in non-production environments to avoid irreversible data loss.
  terminationPolicy: Delete
  # Specifies a list of ClusterComponentSpec objects used to define the individual components that make up a Cluster. This field allows for detailed configuration of each component within the Cluster.
  # Note: `shardingSpecs` and `componentSpecs` cannot both be empty; at least one must be defined to configure a cluster.
  # ClusterComponentSpec defines the specifications for a Component in a Cluster.
  componentSpecs:
    - name: rabbitmq
      componentDef: rabbitmq
      # The serviceVersion is used to determine the version of the Cluster. If the serviceVersion is not specified, the default value is the ServiceVersion defined in ComponentDefinition.
      # ServiceVersion specifies the version of the Service expected to be
      # provisioned by this Component.
      # Valid options are: [3.8.34,3.9.29,3.10.25,3.11.28,3.12.14,3.13.7,4.0.9,4.1.6,4.2.1,4.3.1]
      serviceVersion: 3.13.7
      # Recommended to set `replicas` to [3,5,7]
      # All data/state is replicated across all replicas.
      replicas: 3
      # Specifies the resources required by the Component.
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
kubectl apply -f examples/rabbitmq/cluster.yaml
```

> [!Important]
> Unlike others, on creating the cluster, this example creates a ServiceAccount, Role, and RoleBinding for the RabbitMQ cluster.
> RabbitMQ needs `peer discovery` role to create events and get endpoints. This is essential for discovering other RabbitMQ nodes and forming a cluster.
> When `PulicyRule` API is ready, rules defined in the `Role` can be defined in the `ComponentDefintion.Spec.PolicyRule`. Such that KubeBlocks will automatically create and manage the `Role` and `RoleBinding` for the component.

### Horizontal scaling

> [!Important]
> RabbitMQ quorum queue are designed based on the **Raft consensus algorithm**.
> Make sure to have an odd number of replicas, such as 3, 5, 7, to avoid split-brain scenarios, after scaling out/in the cluster.

#### Scale-out

Horizontal scaling out cluster by adding ONE more  replica:

```yaml
# cat examples/rabbitmq/scale-out.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-scale-out
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: HorizontalScaling
  # Lists HorizontalScaling objects, each specifying scaling requirements for a Component, including desired total replica counts, configurations for new instances, modifications for existing instances, and instance downscaling options
  horizontalScaling:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # Specifies the replica changes for scaling out components
    scaleOut:
      # Specifies the replica changes for the component.
      # add one more replica to current component
      replicaChanges: 1
```

```bash
kubectl apply -f examples/rabbitmq/scale-out.yaml
```

#### Scale-in

Horizontal scaling in cluster by deleting ONE replica:

```yaml
# cat examples/rabbitmq/scale-in.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-scale-in
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: HorizontalScaling
  # Lists HorizontalScaling objects, each specifying scaling requirements for a Component, including desired total replica counts, configurations for new instances, modifications for existing instances, and instance downscaling options
  horizontalScaling:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # Specifies the replica changes for scaling out components
    scaleIn:
      # Specifies the replica changes for the component.
      # add one more replica to current component
      replicaChanges: 1
```

```bash
kubectl apply -f examples/rabbitmq/scale-in.yaml
```

By default, scale-in stops the RabbitMQ application on the highest-numbered replica and removes that node from the cluster.

**Existing clusters** keep their current ComponentDefinition after an addon upgrade. Once a release includes the updated definition, explicitly set the RabbitMQ component's `spec.componentSpecs[].componentDef` to the new versioned name. With `podUpdatePolicy: PreferInPlace`, switching definitions in tests did not restart any Pods when only a comment in the `memberLeave` script changed. A release that also changes the Pod template may trigger a rolling restart.

**If scale-in stalls on an older definition after the application stops**, let the controller finish removing the node. Do not run `forget_cluster_node` manually first. A node the cluster has already forgotten may fail to rejoin.

1. Run `rabbitmqctl start_app` in the departing Pod's `rabbitmq` container. This lets the old script read local cluster status and retry the removal.
2. Leave `/tmp/member_leave.lock` in place if the script expires stale locks automatically. On older versions without lock expiry, remove the stale lock from that Pod's `kbagent` container only if the logs keep reporting “already running”.
3. Wait for the OpsRequest to succeed. Run `rabbitmqctl cluster_status` on each surviving Pod and verify that the departing node is absent from both `Disk Nodes` and `Running Nodes`.

**Khepri (RabbitMQ 4.2+)** clusters should keep at least three replicas for high availability. In tests, healthy clusters scaled from two or three replicas to one. If the cluster is degraded and loses its Raft majority during removal, scale-in may stall.

#### Scale-in/out using Cluster API

Alternatively, you can update the `replicas` field in the `spec.componentSpecs.replicas` section to your desired non-zero number.

```yaml
spec:
  componentSpecs:
    - name: rabbitmq
      componentDef: rabbitmq
      replicas: 3 # Update `replicas` to your desired number
```

### Vertical scaling

Vertical scaling up or down specified components requests and limits cpu or memory resource in the cluster

```yaml
# cat examples/rabbitmq/verticalscale.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-verticalscaling
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: VerticalScaling
  # Lists VerticalScaling objects, each specifying a component and its desired compute resources for vertical scaling.
  verticalScaling:
  - componentName: rabbitmq
    # VerticalScaling refers to the process of adjusting the compute resources (e.g., CPU, memory) allocated to a Component. It defines the parameters required for the operation.
    requests:
      cpu: '1'
      memory: 1Gi
    limits:
      cpu: '1'
      memory: 1Gi

```

```bash
kubectl apply -f examples/rabbitmq/verticalscale.yaml
```

#### Scale-up/down using Cluster API

Alternatively, you may update `spec.componentSpecs.resources` field to the desired resources for vertical scale.

```yaml
spec:
  componentSpecs:
    - name: rabbitmq
      componentDef: rabbitmq
      replicas: 3
      resources:
        requests:
          cpu: "1"       # Update the resources to your need.
          memory: "2Gi"  # Update the resources to your need.
        limits:
          cpu: "2"       # Update the resources to your need.
          memory: "4Gi"  # Update the resources to your need.
```

### Expand volume

> [!NOTE]
> Make sure the storage class you use supports volume expansion.

Check the storage class with following command:

```bash
kubectl get storageclass
```

If the `ALLOWVOLUMEEXPANSION` column is `true`, the storage class supports volume expansion.

To increase size of volume storage with the specified components in the cluster

Increase size of volume storage with the specified components in the cluster

```yaml
# cat examples/rabbitmq/volumeexpand.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-volumeexpansion
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: VolumeExpansion
  # Lists VolumeExpansion objects, each specifying a component and its corresponding volumeClaimTemplates that requires storage expansion.
  volumeExpansion:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # volumeClaimTemplates specifies the storage size and volumeClaimTemplate name.
    volumeClaimTemplates:
    - name: data
      storage: 30Gi

```

```bash
kubectl apply -f examples/rabbitmq/volumeexpand.yaml
```

#### Volume expansion using Cluster API

Alternatively, you may update the `spec.componentSpecs.volumeClaimTemplates.spec.resources.requests.storage` field to the desired size.

```yaml
spec:
  componentSpecs:
    - name: rabbitmq
      componentDef: rabbitmq
      replicas: 3
      volumeClaimTemplates:
        - name: data
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                # specify new size, and make sure it is larger than the current size
                storage: 30Gi
```

### Restart

Restart the specified components in the cluster:

```yaml
# cat examples/rabbitmq/restart.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-restart
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: Restart
  # Lists Components to be restarted. ComponentOps specifies the Component to be operated on.
  restart:
    # Specifies the name of the Component.
  - componentName: rabbitmq

```

```bash
kubectl apply -f examples/rabbitmq/restart.yaml
```

### Stop

Stop the cluster and release all the pods of the cluster, but the storage will be reserved

```yaml
# cat examples/rabbitmq/stop.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-stop
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: Stop

```

```bash
kubectl apply -f examples/rabbitmq/stop.yaml
```

### Start

Start the stopped cluster

```yaml
# cat examples/rabbitmq/start.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-start
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  type: Start

```

```bash
kubectl apply -f examples/rabbitmq/start.yaml
```

### Expose

#### Enable

```yaml
# cat examples/rabbitmq/expose-enable.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-expose-enable
  namespace: demo
spec:
  # Specifies the type of this operation.
  type: Expose
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  # Lists Expose objects, each specifying a Component and its services to be exposed.
  expose:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # Specifies a list of OpsService. When an OpsService is exposed, a corresponding ClusterService will be added to `cluster.spec.services`.
    services:
    - name: internet
      # Determines how the Service is exposed. Defaults to 'ClusterIP'.
      # Valid options are `ClusterIP`, `NodePort`, and `LoadBalancer`.
      serviceType: LoadBalancer
      ports:
        - name: managment
          port: 15672
          targetPort: management
      # Contains cloud provider related parameters if ServiceType is LoadBalancer.
      # [NOTE] Following is an example for Aliyun ACK, please adjust the following annotations as needed.
      annotations:
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-address-type: internet
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-charge-type: ""
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-spec: slb.s1.small
    # Indicates whether the services will be exposed. 'Enable' exposes the services. while 'Disable' removes the exposed Service.
    switch: Enable
```

```bash
kubectl apply -f examples/rabbitmq/expose-enable.yaml
```

#### Disable

```yaml
# cat examples/rabbitmq/expose-disable.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-expose-disable
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  # Lists Expose objects, each specifying a Component and its services to be exposed.
  expose:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # Specifies a list of OpsService. When an OpsService is exposed, a corresponding ClusterService will be added to `cluster.spec.services`.
    services:
    - name: internet
      serviceType: LoadBalancer
    # Indicates whether the services will be exposed. 'Enable' exposes the services. while 'Disable' removes the exposed Service.
    switch: Disable
  # Specifies the maximum number of seconds the OpsRequest will wait for its start conditions to be met before aborting. If set to 0 (default), the start conditions must be met immediately for the OpsRequest to proceed.
  preConditionDeadlineSeconds: 0
  type: Expose

```

```bash
kubectl apply -f examples/rabbitmq/expose-disable.yaml
```

#### Expose SVC using Cluster API

Alternatively, you may expose service by updating `spec.services`

```yaml
spec:
  services:
    # add annotation for cloud loadbalancer if
    # services.spec.type is LoadBalancer
    # here we use annotation for alibaba cloud for example
  - annotations:
      # aws annotations
      service.beta.kubernetes.io/aws-load-balancer-type: nlb  # Use Network Load Balancer
      service.beta.kubernetes.io/aws-load-balancer-internal: "true"  # or "false" for internet
    componentSelector: rabbitmq
    name: rabbitmq-vpc
    serviceName: rabbitmq-vpc
    spec:  # defines the behavior of a K8s service.
      ipFamilyPolicy: PreferDualStack
      ports:
      - name: tcp-rabbitmq
        # port to expose
        port: 15672 # port 15672 for rabbitmq management console
        protocol: TCP
        targetPort: management
      type: LoadBalancer
```

If the service is of type `LoadBalancer`, please add annotations for cloud loadbalancer depending on the cloud provider you are using. Here list annotations for some cloud providers:

```yaml
# alibaba cloud
service.beta.kubernetes.io/alibaba-cloud-loadbalancer-address-type: "internet"  # or "intranet"

# aws
service.beta.kubernetes.io/aws-load-balancer-type: nlb  # Use Network Load Balancer
service.beta.kubernetes.io/aws-load-balancer-internal: "true"  # or "false" for internet

# azure
service.beta.kubernetes.io/azure-load-balancer-internal: "true" # or "false" for internet

# gcp
networking.gke.io/load-balancer-type: "Internal" # for internal access
cloud.google.com/l4-rbs: "enabled" # for internet
```

Please consult your cloud provider for more accurate and update-to-date information.

### Reconfigure

A database reconfiguration is the process of modifying database parameters, settings, or configurations to improve performance, security, or availability. The reconfiguration can be either:

- Dynamic: Applied without restart
- Static: Requires database restart

Reconfigure parameters with the specified components in the cluster

```yaml
# cat examples/rabbitmq/reconfigure.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-reconfiguring
  namespace: demo
spec:
  # Specifies the type of this operation.
  type: Reconfiguring
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: mycluster
  # Instructs the system to bypass pre-checks (including cluster state checks and customized pre-conditions hooks) and immediately execute the opsRequest, except for the opsRequest of 'Start' type, which will still undergo pre-checks even if `force` is true.  Note: Once set, the `force` field is immutable and cannot be updated.
  force: false
  # Specifies a component and its configuration updates. This field is deprecated and replaced by `reconfigures`.
  reconfigures:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    parameters:
      # Represents the name of the parameter that is to be updated.
      # `channel_max` is a static parameter in rabbitmq
    - key: channel_max
      # Represents the parameter values that are to be updated.
      # If set to nil, the parameter defined by the Key field will be removed from the configuration file.
      value: "4096"
```

```bash
kubectl apply -f examples/rabbitmq/reconfigure.yaml
```

This example will change the `channel_max` to `4096`.

> In RabbitMQ, the `channel_max` parameter is used to set the maximum number of channels that a client can open on a single connection. It is a static parameter, so the change will take effect after restarting the database.

To verify the change, you may login to any replica and run the following command:

```bash
rabbitmq-diagnostics environment
```

### Observability

There are various ways to monitor the cluster. Here we use Prometheus and Grafana to demonstrate how to monitor the cluster.

#### Installing the Prometheus Operator

You may skip this step if you have already installed the Prometheus Operator.
Or you can follow the steps in [How to install the Prometheus Operator](../docs/install-prometheus.md) to install the Prometheus Operator.

##### Step 1. Create PodMonitor

Apply the `PodMonitor` file to monitor the cluster:

```yaml
# cat examples/rabbitmq/pod-monitor.yaml

apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: rabbitmq-cluster-pod-monitor
  namespace: demo
  labels:               # this is labels set in `prometheus.spec.podMonitorSelector`
    release: prometheus
spec:
  jobLabel: app.kubernetes.io/managed-by
  # defines the labels which are transferred from the
  # associated Kubernetes `Pod` object onto the ingested metrics
  # set the lables w.r.t you own needs
  podTargetLabels:
  - app.kubernetes.io/instance
  - app.kubernetes.io/managed-by
  - apps.kubeblocks.io/component-name
  - apps.kubeblocks.io/pod-name
  podMetricsEndpoints:
    - path: /metrics
      port: prometheus
      scheme: http
  namespaceSelector:
    matchNames:
      - demo
  selector:
    matchLabels:
      app.kubernetes.io/instance: rabbitmq-cluster
      apps.kubeblocks.io/component-name: rabbitmq
```

```bash
kubectl apply -f examples/rabbitmq/pod-monitor.yaml
```

It sets path to `/metrics` and port to `prometheus` (for container port `15692`).

```yaml
    - path: /metrics
      port: prometheus
      scheme: http
```

##### Step 2. Access the Grafana Dashboard

Login to the Grafana dashboard and import the dashboard.
You can import the dashboard from [Grafana RabbitMQ-Overview](https://grafana.com/grafana/dashboards/10991-rabbitmq-overview/).

> [!NOTE]
> Make sure the labels are set correctly in the `PodMonitor` file to match the dashboard.

### Delete

If you want to delete the cluster and all its resource, you can modify the termination policy and then delete the cluster

```bash
kubectl patch cluster -n demo rabbitmq-cluster -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type="merge"

kubectl delete -f examples/rabbitmq/cluster.yaml
```

## Appendix

### How to access RabbitMQ Management Console

To access the RabbitMQ Management console (at port `15672`), you can:

- Option 1. Expose the RabbitMQ cluster service:

```yaml
# cat examples/rabbitmq/expose-enable.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: rabbitmq-expose-enable
  namespace: demo
spec:
  # Specifies the type of this operation.
  type: Expose
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: rabbitmq-cluster
  # Lists Expose objects, each specifying a Component and its services to be exposed.
  expose:
    # Specifies the name of the Component.
  - componentName: rabbitmq
    # Specifies a list of OpsService. When an OpsService is exposed, a corresponding ClusterService will be added to `cluster.spec.services`.
    services:
    - name: internet
      # Determines how the Service is exposed. Defaults to 'ClusterIP'.
      # Valid options are `ClusterIP`, `NodePort`, and `LoadBalancer`.
      serviceType: LoadBalancer
      ports:
        - name: managment
          port: 15672
          targetPort: management
      # Contains cloud provider related parameters if ServiceType is LoadBalancer.
      # [NOTE] Following is an example for Aliyun ACK, please adjust the following annotations as needed.
      annotations:
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-address-type: internet
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-charge-type: ""
        service.beta.kubernetes.io/alibaba-cloud-loadbalancer-spec: slb.s1.small
    # Indicates whether the services will be exposed. 'Enable' exposes the services. while 'Disable' removes the exposed Service.
    switch: Enable
```

```bash
kubectl apply -f examples/rabbitmq/expose-enable.yaml
```

- Option 2. Use port-forwarding:

```bash
kubectl port-forward svc/rabbitmq-cluster-rabbitmq 15672:15672
```

Then log in to the RabbitMQ Management console at `http://<localhost>:<port>/` with the user and password.

The user and password can be found in the cluster secrets named after `<clusterName>-<cmpName>-account-<accountName>`. In this case, the secret name is `rabbitmq-cluster-rabbitmq-account-root`.

```bash
# get user name
kubectl get secrets -n demo rabbitmq-cluster-rabbitmq-account-root -o jsonpath='{.data.username}' | base64 -d
# get password
kubectl get secrets -n demo rabbitmq-cluster-rabbitmq-account-root -o jsonpath='{.data.password}' | base64 -d
```
