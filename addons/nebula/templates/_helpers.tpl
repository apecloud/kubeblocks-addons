{{/*
Expand the name of the chart.
*/}}
{{- define "nebula.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "nebula.fullname" -}}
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
Expand the namespace of the chart.
*/}}
{{- define "nebula.namespace" -}}
{{ .Release.Namespace }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "nebula.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "nebula.selectorLabels" -}}
app.kubernetes.io/name: {{ include "nebula.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Nebula cluster labels
*/}}
{{- define "nebula.labels" -}}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ include "nebula.chart" . }}
{{ include "nebula.selectorLabels" . }}
{{- end }}

{{/*
Common annotations
*/}}
{{- define "nebula.annotations" -}}
{{ include "kblib.helm.resourcePolicy" . }}
{{ include "nebula.apiVersion" . }}
{{- end }}

{{/*
API version annotation
*/}}
{{- define "nebula.apiVersion" -}}
kubeblocks.io/crd-api-version: apps.kubeblocks.io/v1
{{- end }}

{{/*
Define nebula metad component definition name
*/}}
{{- define "nebula-metad.cmpdName" -}}
nebula-metad-{{ .Chart.Version }}
{{- end -}}

{{/*
Define nebula metad component definition regex pattern
*/}}
{{- define "nebula-metad.cmpdRegexpPattern" -}}
^nebula-metad-
{{- end -}}

{{/*
Define nebula metad configuration template name
*/}}
{{- define "nebula-metad.configTemplateName" -}}
nebula-metad-config-template
{{- end -}}

{{/*
Define nebula graphd component definition name
*/}}
{{- define "nebula-graphd.cmpdName" -}}
nebula-graphd-{{ .Chart.Version }}
{{- end -}}

{{/*
Define nebula graphd component definition regex pattern
*/}}
{{- define "nebula-graphd.cmpdRegexpPattern" -}}
^nebula-graphd-
{{- end -}}

{{/*
Define nebula graphd configuration template name
*/}}
{{- define "nebula-graphd.configTemplateName" -}}
nebula-graphd-config-template
{{- end -}}

{{/*
Define nebula storaged component definition name
*/}}
{{- define "nebula-storaged.cmpdName" -}}
nebula-storaged-{{ .Chart.Version }}
{{- end -}}

{{/*
Define nebula storaged component definition regex pattern
*/}}
{{- define "nebula-storaged.cmpdRegexpPattern" -}}
^nebula-storaged-
{{- end -}}

{{/*
Define nebula storaged configuration template name
*/}}
{{- define "nebula-storaged.configTemplateName" -}}
nebula-storaged-config-template
{{- end -}}

{{/*
Define nebula storaged scripts template name
*/}}
{{- define "nebula.scriptsTemplateName" -}}
nebula-scripts-template
{{- end -}}

{{- define "nebula.config.reconfigureAction" -}}
reconfigure:
  exec:
    container: {{ .container }}
    targetPodSelector: All
    command:
      - /bin/sh
      - -c
      - |
        set -eu

        /scripts/update-parameter.sh "$1" "$2"
      - --
{{- end -}}


{{- define "nebula.brImage" -}}
{{- $br := .Values.images.nebula.br -}}
{{ $br.registry | default (.Values.images.registry | default "docker.io") }}/{{ $br.repository }}:{{ $br.tag }}
{{- end -}}

{{/*
Define logrotate container
*/}}
{{- define "nebula.graphdAgentContainer" -}}
- name: agent
  image: {{ $.Values.images.nebula.agent.registry | default ( $.Values.images.registry | default "docker.io" ) }}/{{ $.Values.images.nebula.agent.repository }}:3.7.1
  imagePullPolicy: {{default .Values.images.pullPolicy "IfNotPresent"}}
  command:
  - /bin/sh
  - -ecx
  - sh /scripts/logrotate.sh; cron -f -l 2
  env:
  - name: LOGROTATE_ROTATE
    value: "6"
  - name: LOGROTATE_SIZE
    value: 500M
  volumeMounts:
  - mountPath: /usr/local/nebula/logs
    name: logs
  - mountPath: /scripts
    name: scripts
{{- end -}}

{{/*
Define agent container
*/}}
{{- define "nebula.agentContainer" -}}
- name: agent
  image: {{ $.Values.images.nebula.agent.registry | default ( $.Values.images.registry | default "docker.io" ) }}/{{ $.Values.images.nebula.agent.repository }}:3.7.1
  imagePullPolicy: {{ default $.Values.images.pullPolicy "IfNotPresent"}}
  command:
  - /bin/bash
  - -ecx
  - sh /scripts/start-agent.sh
  env:
  - name: LOGROTATE_ROTATE
    value: "6"
  - name: LOGROTATE_SIZE
    value: 500M
  - name: RATE_LIMIT
    value: "524288000"
  - name: POD_NAME
    valueFrom:
      fieldRef:
        apiVersion: v1
        fieldPath: metadata.name
  - name: CLUSTER_NAMESPACE
    valueFrom:
      fieldRef:
        apiVersion: v1
        fieldPath: metadata.namespace
  - name: POD_FQDN
    value: $(POD_NAME).$(COMPONENT_NAME)-headless.$(CLUSTER_NAMESPACE).svc.$(CLUSTER_DOMAIN)
  volumeMounts:
  - mountPath: /usr/local/nebula/data
    name: data
  - mountPath: /usr/local/nebula/logs
    name: logs
  - mountPath: /usr/local/nebula/etc
    name: nebula-metad
  - mountPath: /scripts
    name: scripts
  ports:
  - containerPort: 8888
    name: agent
    protocol: TCP
  - containerPort: 8999
    name: restore-agent
    protocol: TCP
{{- end -}}

{{- define "nebula.exporterContainer" -}}
- name: exporter
  image: {{ $.Values.images.nebula.exporter.registry | default ( $.Values.images.registry | default "docker.io" ) }}/{{ $.Values.images.nebula.exporter.repository }}:v3.8.0
  imagePullPolicy: {{ default $.Values.images.pullPolicy "IfNotPresent"}}
  command:
  - /bin/sh
  - -ecx
  - /scripts/start-exporter.sh
  env:
  - name: POD_NAME
    valueFrom:
      fieldRef:
        apiVersion: v1
        fieldPath: metadata.name
  - name: CLUSTER_NAMESPACE
    valueFrom:
      fieldRef:
        apiVersion: v1
        fieldPath: metadata.namespace
  - name: POD_FQDN
    value: $(POD_NAME).$(COMPONENT_NAME)-headless.$(CLUSTER_NAMESPACE).svc.$(CLUSTER_DOMAIN)
  ports:
  - containerPort: 9100
    name: metrics
    protocol: TCP
  volumeMounts:
  - mountPath: /scripts
    name: scripts
{{- end -}}
