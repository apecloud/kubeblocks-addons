{{/*
Expand the name of the chart.
*/}}
{{- define "clickhouse-cluster.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "clickhouse-cluster.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "clickhouse-cluster.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}


{{/*
Dynamic component definition name for clickhouse.
In withZookeeper mode with a legacy version (ClickHouse 22.x and earlier), use
the clickhouse-22 ComponentDefinition, which injects a keeper-image initContainer
that runs zk_create_root before the server starts.
*/}}
{{- define "clickhouse-cluster.cmpdName" -}}
{{- if semverCompare "<23.0.0" (.Values.version | default "") -}}
clickhouse-22-1
{{- else -}}
clickhouse-1
{{- end -}}
{{- end }}

{{/*
Dynamic component definition name for clickhouse-keeper.
For a legacy version (ClickHouse 22.x and earlier), use the
clickhouse-keeper-22 ComponentDefinition, which copies clickhouse-keeper-client
to the shared-tools volume.
*/}}
{{- define "clickhouse-cluster.keeperCmpdName" -}}
{{- if semverCompare "<23.0.0" (.Values.version | default "") -}}
clickhouse-keeper-22-1
{{- else -}}
clickhouse-keeper-1
{{- end -}}
{{- end }}

{{/*
Common labels
*/}}
{{- define "clickhouse-cluster.labels" -}}
helm.sh/chart: {{ include "clickhouse-cluster.chart" . }}
{{ include "clickhouse-cluster.selectorLabels" . }}
{{- if .Values.version }}
app.kubernetes.io/version: {{ .Values.version | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "clickhouse-cluster.selectorLabels" -}}
app.kubernetes.io/name: {{ include "clickhouse-cluster.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "clustername" -}}
{{ .Release.Name }}
{{- end}}

{{/*
TLS file
*/}}
{{- define "clickhouse-cluster.tls" }}
tls: {{ $.Values.tls.enabled }}
{{- if $.Values.tls.enabled }}
issuer:
  name: {{ $.Values.tls.issuer }}
  {{- if eq $.Values.tls.issuer "UserProvided" }}
  secretRef:
    name: {{ $.Values.tls.secretName }}
    ca: ca.crt
    cert: tls.crt
    key: tls.key
  {{- end }}
{{- end }}
{{- end }}

{{/*
Define clickhouse keeper componentSpec with ComponentDefinition.
*/}}
{{- define "clickhouse-keeper-component" -}}
- name: ch-keeper
  componentDef: {{ include "clickhouse-cluster.keeperCmpdName" . }}
  replicas: {{ .Values.keeper.replicas }}
  disableExporter: {{ $.Values.disableExporter | default "false" }}
  serviceVersion: {{ $.Values.version }}
  {{- with .Values.keeper.tolerations }}
  tolerations: {{ .| toYaml | nindent 4 }}
  {{- end }}
  services:
  - name: default
    serviceType: {{ ternary "NodePort" "ClusterIP" (.Values.nodePortEnabled | default false) }}
  resources:
    limits:
      cpu: {{ .Values.keeper.cpu | quote }}
      memory: {{ print .Values.keeper.memory "Gi" | quote }}
    requests:
      cpu: {{ .Values.keeper.cpu | quote }}
      memory: {{ print .Values.keeper.memory "Gi" | quote }}
  systemAccounts:
    - name: admin
      passwordConfig:
        length: 10
        numDigits: 5
        numSymbols: 0
        letterCase: MixedCases
        seed: {{ include "kblib.clusterName" . }}
  volumeClaimTemplates:
    - name: data
      spec:
      {{- if .Values.keeper.storageClassName }}
          storageClassName: {{ .Values.keeper.storageClassName | quote }}
          {{- end }}
        accessModes:
          - ReadWriteOnce
        resources:
          requests:
            storage: {{ print .Values.keeper.storage "Gi" }}
  {{- include "clickhouse-cluster.tls" . | indent 2 }}
{{- end }}

{{/*
Define clickhouse shardingComponentSpec with ComponentDefinition.
*/}}
{{- define "clickhouse-sharding-component" -}}
- name: clickhouse
  shards: {{ .Values.shards }}
  template:
    name: clickhouse
    componentDef: {{ include "clickhouse-cluster.cmpdName" . }}
    env:
    - name: "INIT_CLUSTER_NAME"
      value: "{{ .Values.clickhouse.initClusterName }}"
    configs:
    - name: clickhouse-tpl
      variables:
        INIT_CLUSTER_NAME: "{{ .Values.clickhouse.initClusterName }}"
    replicas: {{ $.Values.replicas | default 2 }}
    disableExporter: {{ $.Values.disableExporter | default "false" }}
    serviceVersion: {{ $.Values.version }}
    services:
    - name: default
      serviceType: {{ ternary "NodePort" "ClusterIP" (.Values.nodePortEnabled | default false) }}
    {{- include "clickhouse-cluster.serviceRefs" . | indent 4 }}
    systemAccounts:
    - name: admin
      passwordConfig:
        length: 10
        numDigits: 5
        numSymbols: 0
        letterCase: MixedCases
        seed: {{ include "kblib.clusterName" . }}
    {{- with $.Values.tolerations }}
    tolerations: {{ .| toYaml | nindent 6 }}
    {{- end }}
    {{- include "kblib.componentResources" . | indent 4 }}
    {{- include "kblib.componentStorages" . | indent 4 }}
    {{- include "clickhouse-cluster.tls" . | indent 4 }}
{{- end }}

{{/*
Define serviceRefs for external ZooKeeper clusters.
Rendered only in the withZookeeper mode. Renders the primary ZooKeeper
reference (clickhouseZookeeper) and up to 7 auxiliary ZooKeeper references
(clickhouseAuxZookeeper1..7), matching the serviceRefDeclarations in the
clickhouse ComponentDefinition.
*/}}
{{- define "clickhouse-cluster.serviceRefs" -}}
{{- if eq $.Values.mode "withZookeeper" }}
{{- $zookeeper := required "zookeeper is required when mode is withZookeeper" .Values.zookeeper }}
{{- $primary := required "zookeeper.primary is required when mode is withZookeeper" $zookeeper.primary }}
{{- $_ := required "zookeeper.primary.cluster is required when mode is withZookeeper" $primary.cluster }}
{{- $serviceRefs := list (dict "name" "clickhouseZookeeper" "ref" $primary) }}
{{- if and .Values.zookeeper .Values.zookeeper.auxiliary }}
{{- range $idx, $aux := .Values.zookeeper.auxiliary }}
{{- if lt $idx 7 }}
{{- $_ := required (printf "zookeeper.auxiliary[%d].cluster is required" $idx) $aux.cluster }}
{{- $serviceRefs = append $serviceRefs (dict "name" (printf "clickhouseAuxZookeeper%d" (add $idx 1)) "ref" $aux) }}
{{- end }}
{{- end }}
{{- end }}
serviceRefs:
{{- range $serviceRefs }}
  - name: {{ .name }}
    namespace: {{ .ref.namespace | default $.Release.Namespace | quote }}
    clusterServiceSelector:
      cluster: {{ .ref.cluster | quote }}
      podFQDNs:
        component: {{ .ref.component | default "zookeeper" }}
{{- end }}
{{- end }}
{{- end }}
