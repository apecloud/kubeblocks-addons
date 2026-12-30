{{- define "mysql.rotationName" -}}
{{- printf "%s-mgr-logrotate-%s" (include "mysql.cmpdNamePrefix" .) .Chart.Version -}}
{{- end -}}

{{- define "mysql.rotationSidecar" -}}
- name: mysql-logrotate
  imagePullPolicy: {{ include "mysql.imagePullPolicy" . }}
  command: ["/bin/bash", "/rotation/rotate.sh"]
  securityContext:
    allowPrivilegeEscalation: false
  env:
    - name: MYSQL_PWD
      value: $(MYSQL_ROTATION_PASSWORD)
    - name: ROTATION_INTERVAL
      value: {{ .Values.mgrLogRotation.intervalSeconds | quote }}
  resources:
    requests: {cpu: 20m, memory: 32Mi}
    limits: {cpu: 200m, memory: 128Mi}
  volumeMounts:
    - name: data
      subPath: log
      mountPath: /logs
    - name: rotation-tools
      mountPath: /rotation
      readOnly: true
{{- end -}}
