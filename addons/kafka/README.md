# Kafka

Apache Kafka is a distributed streaming platform designed to build real-time pipelines and can be used as a message broker or as a replacement for a log aggregation solution for big data applications.

- A broker is a Kafka server that stores data and handles requests from producers and consumers. Kafka clusters consist of multiple brokers, each identified by a unique ID. Brokers work together to distribute and replicate data across the cluster.
- KRaft was introduced in Kafka 3.3.1 in October 2022 as an alternative to Zookeeper. A subset of brokers are designated as controllers, and these controllers provide the consensus services that used to be provided by Zookeeper.

## Features In KubeBlocks

### Lifecycle Management

| Topology | Horizontal<br/>scaling | Vertical <br/>scaling | Expand<br/>volume | Restart   | Stop/Start | Configure | Expose | Switchover |
|----------|------------------------|-----------------------|-------------------|-----------|------------|-----------|--------|------------|
| Combined | No (scaling stalls)    | Yes                   | Yes               | Yes       | Yes        | Yes       | Yes    | N/A   |
| Separated | Broker only           | Yes                   | Yes               | Yes       | Yes        | Yes       | Yes    | N/A   |

- Combine Mode: KRaft (Controller) and Broker components are combined in the same pod.
- Separated Mode: KRaft (Controller) and Broker components are deployed in different pods.

### Backup and Restore

| Feature     | Method | Description |
|-------------|--------|------------|
| N/A | N/A | N/A |

### Versions

| Versions |
|----------|
| 3.3.2 |
| 2.8.2 |

## Prerequisites

- Kubernetes cluster >= v1.21
- `kubectl` installed, refer to [K8s Install Tools](https://kubernetes.io/docs/tasks/tools/)
- Helm, refer to [Installing Helm](https://helm.sh/docs/intro/install/)
- KubeBlocks installed and running, refer to [Install Kubeblocks](../docs/prerequisites.md)
- Kafka Addon Enabled, refer to [Install Addons](../docs/install-addon.md)
- Create K8s Namespace `demo`, to keep resources created in this tutorial isolated:

  ```bash
  kubectl create ns demo
  ```

## System account password compatibility

This chart requires KubeBlocks `>=1.2.0` with the `apps.kubeblocks.io/v1`
ComponentDefinition schema and controller supporting `systemAccounts[].passwordConfig`.
The `client` and `admin` initialization accounts in the combined KRaft, separate
broker, and Kafka 2.x broker definitions use this field. Each retains the existing
16-character, 8-digit, mixed-case policy; `numSymbols` remains omitted and defaults
to zero. The legacy `passwordGenerationPolicy` field is no longer emitted.

This migration keeps chart version `1.2.0-alpha.1.test.1`, resource names,
ComponentVersion compatibility rules, and the existing immutable-check annotation
unchanged. It does not rotate existing account Secrets or repair previously created
credentials. Applying changes to an existing same-name ComponentDefinition depends
on the installed KubeBlocks admission rules. Install and upgrade rendering are
covered by offline tests; they do not establish a successful live upgrade or
credential migration. Older KubeBlocks CRDs that only accept the legacy field are
not supported by this chart.

## Examples

### Create

Create a Kafka cluster with combined controller and broker components.
For `combined_monitor`, `2Gi` memory is the recommended minimum for the
`kafka-combine` component when broker, controller, exporter validation, and
in-pod workload tools share the same pod memory budget; smaller limits are not
recommended for this topology.

```yaml
# cat examples/kafka/cluster-combined.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: kafka-combined-cluster
  namespace: demo
spec:
  # Specifies the behavior when a Cluster is deleted.
  # Valid options are: [DoNotTerminate, Delete, WipeOut] (`Halt` is deprecated since KB 0.9)
  # - `DoNotTerminate`: Prevents deletion of the Cluster. This policy ensures that all resources remain intact.
  # - `Delete`: Extends the `Halt` policy by also removing PVCs, leading to a thorough cleanup while removing all persistent data.
  # - `WipeOut`: An aggressive policy that deletes all Cluster resources, including volume snapshots and backups in external storage. This results in complete data removal and should be used cautiously, primarily in non-production environments to avoid irreversible data loss.
  terminationPolicy: Delete
  # Specifies the name of the ClusterDefinition to use when creating a Cluster.
  # Note: DO NOT UPDATE THIS FIELD
  # The value must be `kafaka` to create a Kafka Cluster
  clusterDef: kafka
  # Specifies the name of the ClusterTopology to be used when creating the
  # Cluster.
  # - combined: combined Kafka controller (KRaft) and broker in one Component
  # - combined_monitor: combined mode with monitor component
  # - separated: separated KRaft and Broker Components.
  # - separated_monitor: separated mode with monitor component
  # Valid options are: [combined,combined_monitor,separated,separated_monitor]
  topology: combined_monitor
  # Specifies a list of ClusterComponentSpec objects used to define the
  # individual Components that make up a Cluster.
  # This field allows for detailed configuration of each Component within the Cluster
  componentSpecs:
    - name: kafka-combine
      env:
        - name: KB_KAFKA_BROKER_HEAP # use this ENV to set BROKER HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
        - name: KB_KAFKA_CONTROLLER_HEAP # use this ENV to set CONTOLLER_HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
          # Whether to enable direct Pod IP address access mode.
          # - If set to 'true', Kafka clients will connect to Brokers using the Pod IP address directly.
          # - If set to 'false', Kafka clients will connect to Brokers using the Headless Service's FQDN.
        - name: KB_BROKER_DIRECT_POD_ACCESS
          value: "false"
      # Update `replicas` to your need.
      replicas: 1
      # Specifies the resources required by the Component.
      resources:
        limits:
          cpu: "1"
          memory: "2Gi"
        requests:
          cpu: "0.5"
          memory: "2Gi"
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
                storage: 20Gi
        - name: metadata
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 1Gi
    - name: kafka-exporter # component for exporter
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "1Gi"
        requests:
          cpu: "0.1"
          memory: "0.2Gi"
```

```bash
kubectl apply -f examples/kafka/cluster-combined.yaml
```

Create a Kafka cluster with separated controller and broker components:

```yaml
# cat examples/kafka/cluster-separated.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: kafka-separated-cluster
  namespace: demo
spec:
  # Specifies the behavior when a Cluster is deleted.
  # Valid options are: [DoNotTerminate, Delete, WipeOut] (`Halt` is deprecated since KB 0.9)
  # - `DoNotTerminate`: Prevents deletion of the Cluster. This policy ensures that all resources remain intact.
  # - `Delete`: Extends the `Halt` policy by also removing PVCs, leading to a thorough cleanup while removing all persistent data.
  # - `WipeOut`: An aggressive policy that deletes all Cluster resources, including volume snapshots and backups in external storage. This results in complete data removal and should be used cautiously, primarily in non-production environments to avoid irreversible data loss.
  terminationPolicy: Delete
  # Specifies the name of the ClusterDefinition to use when creating a Cluster.
  # Note: DO NOT UPDATE THIS FIELD
  # The value must be `kafaka` to create a Kafka Cluster
  clusterDef: kafka
  # Specifies the name of the ClusterTopology to be used when creating the
  # Cluster.
  # - combined: combined Kafka controller (KRaft) and broker in one Component
  # - combined_monitor: combined mode with monitor component
  # - separated: separated KRaft and Broker Components.
  # - separated_monitor: separated mode with monitor component
  # Valid options are: [combined,combined_monitor,separated,separated_monitor]
  topology: separated_monitor
  # Specifies a list of ClusterComponentSpec objects used to define the
  # individual Components that make up a Cluster.
  # This field allows for detailed configuration of each Component within the Cluster
  componentSpecs:
    - name: kafka-broker
      replicas: 1
      serviceVersion: 3.3.2
      services:
        - name: advertised-listener
          serviceType: ClusterIP
          podService: true
      resources:
        limits:
          cpu: "0.5"
          memory: "0.5Gi"
        requests:
          cpu: "0.5"
          memory: "0.5Gi"
      env:
        - name: KB_KAFKA_BROKER_HEAP # use this ENV to set BROKER HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
        - name: KB_KAFKA_CONTROLLER_HEAP # use this ENV to set CONTOLLER_HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
          # Whether to enable direct Pod IP address access mode.
          # - If set to 'true', Kafka clients will connect to Brokers using the Pod IP address directly.
          # - If set to 'false', Kafka clients will connect to Brokers using the Headless Service's FQDN
          # and service `advertised-listener` must be set with "podService: true".
        - name: KB_BROKER_DIRECT_POD_ACCESS
          value: "false"
      volumeClaimTemplates:
        - name: data
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 20Gi
        - name: metadata
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 1Gi
    - name: kafka-controller
      serviceVersion: 3.3.2
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "0.5Gi"
        requests:
          cpu: "0.5"
          memory: "0.5Gi"
      volumeClaimTemplates:
        - name: metadata
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 1Gi
    - name: kafka-exporter
      serviceVersion: 1.6.0
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "1Gi"
        requests:
          cpu: "0.1"
          memory: "0.2Gi"
```

```bash
kubectl apply -f examples/kafka/cluster-separated.yaml
```

We also maintain an 2.x version, which will rely on an external zookeeper cluster to work. Refer to `cluster-2x-ext-zk-svc-descriptor.yaml` to get an reference config.

#### With authentication enabled
We currently support SASL/SCRAM auth for 2.x version. If you want to enable it, set `KB_KAFKA_ENABLE_SASL_SCRAM` to `true`
for both broker and exporter components.

When the cluster creation is done, refer to a secret named `$(CLUSTER_NAME)$-kafka-broker-account-admin` to get the username/password.

### Horizontal scaling

> [!IMPORTANT]
> This addon uses a static KRaft voter set. Choose the replica counts for `kafka-combine` and
> `kafka-controller` when you create the cluster. Neither component supports online horizontal scaling.
> Only `kafka-broker` in a separated cluster supports online scale-out and scale-in.

#### Scale-out

> [!WARNING]
> For `kafka-combine`, KubeBlocks may have already created and started a new Pod when `memberJoin` fails.
> Scale-out stalls and the Component reports a `MemberJoin` failure event.

This example adds one replica to `kafka-broker` in `kafka-separated-cluster`.

```yaml
# cat examples/kafka/scale-out.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-broker-scale-out
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-separated-cluster
  type: HorizontalScaling
  # Lists HorizontalScaling objects, each specifying scaling requirements for a Component, including desired total replica counts, configurations for new instances, modifications for existing instances, and instance downscaling options
  horizontalScaling:
    # Specifies the name of the Component.
  - componentName: kafka-broker
    # Specifies the replica changes for scaling in components
    scaleOut:
      # Specifies the replica changes for the component.
      # add one more replica to current component
      replicaChanges: 1

```

```bash
kubectl apply -f examples/kafka/scale-out.yaml
```

After applying the operation, you will see a new pod created. You can check the progress of the scaling operation with following command:

```bash
kubectl describe -n demo ops kafka-broker-scale-out
```

#### Scale-in

> [!WARNING]
> For `kafka-combine`, `memberLeave` fails and scale-in stalls. KubeBlocks leaves the Pod in place
> and reports a `MemberLeave` failure event on the Component.

This example removes one replica from `kafka-broker` in `kafka-separated-cluster`.

```yaml
# cat examples/kafka/scale-in.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-broker-scale-in
  namespace: demo
spec:
  clusterName: kafka-separated-cluster
  type: HorizontalScaling
  horizontalScaling:
  - componentName: kafka-broker
    scaleIn:
      replicaChanges: 1
```

```bash
kubectl apply -f examples/kafka/scale-in.yaml
```

#### Scale-in/out using Cluster API

In a separated cluster, set `spec.componentSpecs[].replicas` for `kafka-broker` to the desired non-zero count.
Changing `kafka-combine` replicas directly also stalls the operation after the Cluster spec changes.

```yaml
# snippet of cluster-separated.yaml — broker-only example
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: kafka-separated-cluster
  namespace: demo
spec:
  componentSpecs:
    - name: kafka-broker
      replicas: 1 # Set the number of replicas to your desired number
```

#### Recover from an accidental change to `kafka-combine` replicas

A scaling OpsRequest stays `Running` while the operation is stalled. If you set `spec.timeoutSeconds`,
the request becomes `Aborted` when the timeout expires. The Cluster spec keeps the requested replica count.

Undo the change promptly, before restarting any combined Pods.

- If the OpsRequest is `Running`, set `spec.cancel: true` on it. KubeBlocks restores `replicas`,
  `offlineInstances` and `instances` together.
- If the OpsRequest is `Aborted`, restore the original `spec.componentSpecs[].replicas` for
  `kafka-combine`. If the request specified instances to take offline (for example, via
  `scaleIn.onlineInstancesToOffline`) or instance templates, also restore `offlineInstances` and `instances`.
  Read the original values from the OpsRequest's `status.lastConfiguration.components.kafka-combine`.
  Copy `replicas` and `offlineInstances` to the same fields on the Cluster component and
  `instanceTemplates` to `instances`. A missing field means the original value was empty.
  Clear the corresponding field on the Cluster.
- If you edited the Cluster directly, restore every field you changed.

Restoring only `replicas` leaves any changes to `offlineInstances` in place. KubeBlocks may then
recreate Pods with different ordinals. A combined Pod still refuses to start if its configured voter
IDs differ from those in `quorum-state`. Leave the file intact and restore the original voter set
so the Pod can start again.

### Vertical scaling

Vertical scaling up or down specified components requests and limits cpu or memory resource in the cluster:

```yaml
# cat examples/kafka/verticalscale.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-combined-vscale
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-combined-cluster
  type: VerticalScaling
  # Lists VerticalScaling objects, each specifying a component and its desired compute resources for vertical scaling.
  verticalScaling:
  - componentName: kafka-combine
    # VerticalScaling refers to the process of adjusting the compute resources (e.g., CPU, memory) allocated to a Component. It defines the parameters required for the operation.
    requests:
      cpu: '1'
      memory: 1Gi
    limits:
      cpu: '1'
      memory: 1Gi
```

```bash
kubectl apply -f examples/kafka/verticalscale.yaml
```

#### Scale-up/down using Cluster API

Alternatively, you may update `spec.componentSpecs.resources` field to the desired resources for vertical scale.

```yaml
# snippet of cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
spec:
  componentSpecs:
    - name: kafka-combine
      replicas: 1
      resources:
        requests:
          cpu: "1"       # Update the resources to your need.
          memory: "2Gi"  # Update the resources to your need.
        limits:
          cpu: "2"       # Update the resources to your need.
          memory: "4Gi"  # Update the resources to your need.
```

### Expand volume

Volume expansion is the ability to increase the size of a Persistent Volume Claim (PVC) after it's created. It is introduced in Kubernetes v1.11 and goes GA in Kubernetes v1.24. It allows Kubernetes users to simply edit their PersistentVolumeClaim objects  without requiring any downtime at all if possible.

> [!NOTE]
> Make sure the storage class you use supports volume expansion.

Check the storage class with following command:

```bash
kubectl get storageclass
```

If the `ALLOWVOLUMEEXPANSION` column is `true`, the storage class supports volume expansion.

To increase size of volume storage with the specified components in the cluster:

```yaml
# cat examples/kafka/volumeexpand.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-combined-volumeexpansion
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-combined-cluster
  type: VolumeExpansion
  # Lists VolumeExpansion objects, each specifying a component and its corresponding volumeClaimTemplates that requires storage expansion.
  volumeExpansion:
    # Specifies the name of the Component.
  - componentName: kafka-combine
    # volumeClaimTemplates specifies the storage size and volumeClaimTemplate name.
    volumeClaimTemplates:
    - name: data
      storage: 30Gi

```

```bash
kubectl apply -f examples/kafka/volumeexpand.yaml
```

After the operation, you will see the volume size of the specified component is increased to `30Gi` in this case. Once you've done the change, check the `status.conditions` field of the PVC to see if the resize has completed.

```bash
kubectl get pvc -l app.kubernetes.io/instance=kafka-combined-cluster -n demo
```

#### Volume expansion using Cluster API

Alternatively, you may update the `spec.componentSpecs.volumeClaimTemplates.spec.resources.requests.storage` field to the desired size.

```yaml
# snippet of cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
spec:
  componentSpecs:
    - name: kafka-combine
      volumeClaimTemplates:
        - name: data
          spec:
            storageClassName: "<you-preferred-sc>"
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 30Gi  # specify new size, and make sure it is larger than the current size
        - name: metadata
          spec:
            storageClassName: "<you-preferred-sc>"
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 10Gi  # specify new size, and make sure it is larger than the current size
```

### Restart

After upgrading the addon, run a `Restart` OpsRequest once to activate the new startup check on all
combined Pods. The startup script uses a `subPath` mount, so existing Pods keep the old script until
KubeBlocks recreates them. Resolve any stalled scaling operation first.

```yaml
# cat examples/kafka/restart.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-combine-restart
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-combined-cluster
  type: Restart
  # Lists Components to be restarted. ComponentOps specifies the Component to be operated on.
  restart:
    # Specifies the name of the Component.
  - componentName: kafka-combine

```

```bash
kubectl apply -f examples/kafka/restart.yaml
```

### Stop

Stop the cluster and release all the pods of the cluster, but the storage will be reserved

```yaml
# cat examples/kafka/stop.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name:  kafka-combine-stop
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName:  kafka-combined-cluster
  type: Stop

```

```bash
kubectl apply -f examples/kafka/stop.yaml
```

#### Stop using Cluster API

Alternatively, you may stop the cluster by setting the `spec.componentSpecs.stop` field to `true`.

```yaml
# snippet of cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
spec:
  componentSpecs:
    - name: kafka-combine
      stop: true  # set stop `true` to stop the component
      replicas: 1
```

### Start

Start the stopped cluster

```yaml
# cat examples/kafka/start.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name: kafka-combined-start
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-combined-cluster
  type: Start

```

```bash
kubectl apply -f examples/kafka/start.yaml
```

#### Start using Cluster API

Alternatively, you may start the cluster by setting the `spec.componentSpecs.stop` field to `false`.

```yaml
# snippet of cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
spec:
  componentSpecs:
    - name: kafka-combine
      stop: false  # set to `false` (or remove this field) to start the component
      replicas: 1
```

### Reconfigure

Configure parameters with the specified components in the cluster

```yaml
# cat examples/kafka/configure.yaml
apiVersion: operations.kubeblocks.io/v1alpha1
kind: OpsRequest
metadata:
  name:  kafka-combined-reconfiguring
  namespace: demo
spec:
  # Specifies the name of the Cluster resource that this operation is targeting.
  clusterName: kafka-combined-cluster
  # Instructs the system to bypass pre-checks (including cluster state checks and customized pre-conditions hooks) and immediately execute the opsRequest, except for the opsRequest of 'Start' type, which will still undergo pre-checks even if `force` is true.  Note: Once set, the `force` field is immutable and cannot be updated.
  force: false
  # Specifies a component and its configuration updates. This field is deprecated and replaced by `reconfigures`.
  reconfigures:
    # Specifies the name of the Component.
  - componentName: kafka-combine
   # Contains a list of ConfigurationItem objects, specifying the Component's configuration template name, upgrade policy, and parameter key-value pairs to be updated.
    parameters:
      # Represents the name of the parameter that is to be updated.
    - key: log.flush.interval.ms
      # Represents the parameter values that are to be updated.
      # If set to nil, the parameter defined by the Key field will be removed from the configuration file.
      value: "2000"
  # Specifies the maximum number of seconds the OpsRequest will wait for its start conditions to be met before aborting. If set to 0 (default), the start conditions must be met immediately for the OpsRequest to proceed.
  preConditionDeadlineSeconds: 0
  type: Reconfiguring

```

```bash
kubectl apply -f examples/kafka/configure.yaml
```

This example update `log.flush.interval.ms` parameter of the `kafka-combine` component in the cluster `kafka-combined-cluster` to `1000`.
This parameter is the maximum time in ms that a message in any topic is kept in memory before flushed to disk. If not set, the value in log.flush.scheduler.interval.ms is used.

To verify the configuration change, you may log into the pod and check the configuration file.

```bash
cat  /opt/bitnami/kafka/config/kraft/server.properties | grep 'log.flush.interval.ms'
```

### Delete

If you want to delete the cluster and all its resource, you can modify the termination policy and then delete the cluster

```bash
kubectl patch cluster -n demo kafka-cluster -p '{"spec":{"terminationPolicy":"WipeOut"}}' --type="merge"

kubectl delete cluster -n demo kafka-cluster
```

### Observability

#### Installing the Prometheus Operator

You may skip this step if you have already installed the Prometheus Operator.
Or you can follow the steps in [How to install the Prometheus Operator](../docs/install-prometheus.md) to install the Prometheus Operator.

#### Create Cluster

Create a Kafka cluster with separated controller and broker components for instance:

```yaml
# cat examples/kafka/cluster-separated.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
metadata:
  name: kafka-separated-cluster
  namespace: demo
spec:
  # Specifies the behavior when a Cluster is deleted.
  # Valid options are: [DoNotTerminate, Delete, WipeOut] (`Halt` is deprecated since KB 0.9)
  # - `DoNotTerminate`: Prevents deletion of the Cluster. This policy ensures that all resources remain intact.
  # - `Delete`: Extends the `Halt` policy by also removing PVCs, leading to a thorough cleanup while removing all persistent data.
  # - `WipeOut`: An aggressive policy that deletes all Cluster resources, including volume snapshots and backups in external storage. This results in complete data removal and should be used cautiously, primarily in non-production environments to avoid irreversible data loss.
  terminationPolicy: Delete
  # Specifies the name of the ClusterDefinition to use when creating a Cluster.
  # Note: DO NOT UPDATE THIS FIELD
  # The value must be `kafaka` to create a Kafka Cluster
  clusterDef: kafka
  # Specifies the name of the ClusterTopology to be used when creating the
  # Cluster.
  # - combined: combined Kafka controller (KRaft) and broker in one Component
  # - combined_monitor: combined mode with monitor component
  # - separated: separated KRaft and Broker Components.
  # - separated_monitor: separated mode with monitor component
  # Valid options are: [combined,combined_monitor,separated,separated_monitor]
  topology: separated_monitor
  # Specifies a list of ClusterComponentSpec objects used to define the
  # individual Components that make up a Cluster.
  # This field allows for detailed configuration of each Component within the Cluster
  componentSpecs:
    - name: kafka-broker
      replicas: 1
      serviceVersion: 3.3.2
      services:
        - name: advertised-listener
          serviceType: ClusterIP
          podService: true
      resources:
        limits:
          cpu: "0.5"
          memory: "0.5Gi"
        requests:
          cpu: "0.5"
          memory: "0.5Gi"
      env:
        - name: KB_KAFKA_BROKER_HEAP # use this ENV to set BROKER HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
        - name: KB_KAFKA_CONTROLLER_HEAP # use this ENV to set CONTOLLER_HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
          # Whether to enable direct Pod IP address access mode.
          # - If set to 'true', Kafka clients will connect to Brokers using the Pod IP address directly.
          # - If set to 'false', Kafka clients will connect to Brokers using the Headless Service's FQDN
          # and service `advertised-listener` must be set with "podService: true".
        - name: KB_BROKER_DIRECT_POD_ACCESS
          value: "false"
      volumeClaimTemplates:
        - name: data
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 20Gi
        - name: metadata
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 1Gi
    - name: kafka-controller
      serviceVersion: 3.3.2
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "0.5Gi"
        requests:
          cpu: "0.5"
          memory: "0.5Gi"
      volumeClaimTemplates:
        - name: metadata
          spec:
            storageClassName: ""
            accessModes:
              - ReadWriteOnce
            resources:
              requests:
                storage: 1Gi
    - name: kafka-exporter
      serviceVersion: 1.6.0
      replicas: 1
      resources:
        limits:
          cpu: "0.5"
          memory: "1Gi"
        requests:
          cpu: "0.1"
          memory: "0.2Gi"
```

```bash
kubectl apply -f examples/kafka/cluster-separated.yaml
```

#### Create PodMonitor

##### Step 1. Create PodMonitor

Apply the `PodMonitor` file to monitor the cluster.
Please set the labels correctly in the `PodMonitor` file to match the target pods.

```yaml
# cat pod monitor file
  selector:
    matchLabels:
      app.kubernetes.io/instance: kafka-separated-cluster  # cluster name, set it to your cluster name
      apps.kubeblocks.io/component-name: kafka-controller  # component name
```

- Pod Monitor Kafka JVM:

```yaml
# cat examples/kafka/jvm-pod-monitor.yaml

apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: kafka-jmx-pod-monitor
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
      port: metrics
      scheme: http
  namespaceSelector:
    matchNames:
      - demo
  selector:
    matchLabels:
      app.kubernetes.io/instance: kafka-separated-cluster
      apps.kubeblocks.io/component-name: kafka-controller
```

```bash
kubectl apply -f examples/kafka/jvm-pod-monitor.yaml
```

- Pod Monitor for Kafka Exporter:

```yaml
# cat examples/kafka/exporter-pod-monitor.yaml

apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: kafka-exporter-pod-monitor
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
      port: metrics
      scheme: http
  namespaceSelector:
    matchNames:
      - demo
  selector:
    matchLabels:
      app.kubernetes.io/instance: kafka-separated-cluster
      apps.kubeblocks.io/component-name: kafka-exporter
```

```bash
kubectl apply -f examples/kafka/exporter-pod-monitor.yaml
```

##### Step 2. Accessing the Grafana Dashboard

Login to the Grafana dashboard and import the dashboard.

KubeBlocks provides a Grafana dashboard for monitoring the Kafka cluster. You can find it at [Kafka Dashboard](https://github.com/apecloud/kubeblocks-addons/tree/main/addons/kafka).

> [!NOTE]
>
> - Make sure the labels are set correctly in the `PodMonitor` file to match the dashboard.
> - set `job` to `kubeblocks` on Grafana dashboard to view the metrics.

### FAQ

#### How to Access Kafka Cluster

##### With Direct Pod Access

To connect to the Kafka cluster, you can use the following command to get the service for connection:

```bash
kubectl get svc -l app.kubernetes.io/instance=kafka-combined-cluster -n demo
```

And the excepted output is like below:

```text
NAME                                                         TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
kafka-combined-cluster-kafka-combine-advertised-listener-0   ClusterIP   10.96.221.254   <none>        9092/TCP   28m
```

You can connect to the Kafka cluster using the `CLUSTER-IP` and `PORT`.

##### With NodePort Service

Currently only `nodeport` and `clusterIp` network modes are supported for Kafka
To access the Kafka cluster using the `nodeport` service, you can create Kafka cluster with the following configuration,  refer to [Kafka Network Modes Example](./cluster-combined-nodeport.yaml) for more details.

```yaml
# snippet of cluster.yaml
apiVersion: apps.kubeblocks.io/v1
kind: Cluster
spec:
  componentSpecs:
    - name: kafka-combine
      stop: false  # set to `false` (or remove this field) to start the component
      services:
        - name: advertised-listener
          serviceType: NodePort
          podService: true
      replicas: 1
      env:
        - name: KB_KAFKA_BROKER_HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
        - name: KB_KAFKA_CONTROLLER_HEAP
          value: "-XshowSettings:vm -XX:MaxRAMPercentage=75 -Ddepth=64"
        - name: KB_BROKER_DIRECT_POD_ACCESS # set KB_BROKER_DIRECT_POD_ACCESS to FALSE to disable direct pod access
          value: "false"
```
