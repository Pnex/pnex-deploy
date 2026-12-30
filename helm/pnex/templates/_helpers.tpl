{{/* Resource name prefix: the release name ("pnex" -> pnex-api, pnex-rauthy...). */}}
{{- define "pnex.fullname" -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- end -}}

{{- define "pnex.labels" -}}
app.kubernetes.io/part-of: pnex
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}

{{/* Selector labels of one component: include "pnex.selector" (list . "api") */}}
{{- define "pnex.selector" -}}
{{- $ctx := index . 0 -}}
app.kubernetes.io/name: {{ index . 1 }}
app.kubernetes.io/instance: {{ $ctx.Release.Name }}
{{- end -}}

{{- define "pnex.secretName" -}}
{{- .Values.secrets.existingSecret | default (printf "%s-secrets" (include "pnex.fullname" .)) -}}
{{- end -}}

{{- define "pnex.pgCluster" -}}
{{- printf "%s-pg" (include "pnex.fullname" .) -}}
{{- end -}}

{{- define "pnex.imageTag" -}}
{{- .Values.image.tag | default .Chart.AppVersion -}}
{{- end -}}

{{- define "pnex.platformAdmins" -}}
{{- $admins := list .Values.admin.email -}}
{{- if .Values.admin.extraPlatformAdmins }}{{ $admins = append $admins .Values.admin.extraPlatformAdmins }}{{ end -}}
{{- join "," (compact $admins) -}}
{{- end -}}

{{- define "pnex.registration" -}}
{{- if eq (toString .Values.rauthy.registration) "" -}}
{{- .Values.smtp.enabled -}}
{{- else -}}
{{- .Values.rauthy.registration -}}
{{- end -}}
{{- end -}}

{{/* Environment shared by pnex-server (API) and pnex-builder (worker). */}}
{{- define "pnex.appEnv" -}}
{{- $secret := include "pnex.secretName" . -}}
{{- $fullname := include "pnex.fullname" . -}}
- name: RUST_LOG
  value: {{ .Values.logLevel | quote }}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ include "pnex.pgCluster" . }}-app
      key: uri
- name: RAUTHY_URL
  value: http://{{ $fullname }}-rauthy:8080
- name: RAUTHY_ISSUER_URL
  value: https://{{ .Values.publicHost }}
{{- if .Values.api.lockServerHost }}
- name: PNEX_PROD_HOST
  value: {{ .Values.publicHost | quote }}
{{- end }}
- name: OPENOBSERVE_URL
  value: http://{{ $fullname }}-openobserve:5080
- name: OPENOBSERVE_ROOT_EMAIL
  value: {{ .Values.openobserve.rootEmail | quote }}
- name: OPENOBSERVE_ROOT_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: o2-root-password }
- name: VALKEY_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: valkey-password }
- name: VALKEY_URL
  value: redis://:$(VALKEY_PASSWORD)@{{ $fullname }}-valkey:6379
- name: IGGY_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: iggy-password }
- name: IGGY_URL
  value: iggy://iggy:$(IGGY_PASSWORD)@{{ $fullname }}-iggy:8090
{{- if and .Values.pipelineWorker.enabled .Values.pipelineWorker.streams.enabled }}
- name: PNEX_ARROYO_IGGY_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: iggy-streams-password }
{{- end }}
- name: PNEX_NOTIFY_INTERNAL_TOKEN
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: notify-internal-token }
- name: PNEX_FLOW_RUNTIME_TOKEN
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: flow-runtime-token }
{{- if or (not .Values.openbao.enabled) .Values.openbao.localKeyring }}
# Org secrets vault keyring (`k1:<base64>`): the server refuses to start
# without it, and losing it makes every org secret unreadable. With OpenBao
# it only unwraps data keys not yet migrated.
- name: PNEX_SECRETS_KEYS
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: secrets-keys }
{{- end }}
{{- if .Values.openbao.enabled }}
# Data keys wrapped by OpenBao Transit instead of the local keyring.
- name: PNEX_SECRETS_KEK
  value: openbao
- name: PNEX_OPENBAO_ADDR
  value: http://{{ $fullname }}-openbao:8200
- name: PNEX_OPENBAO_AUTH
  value: kubernetes
- name: PNEX_OPENBAO_ROLE
  value: pnex-backend
{{- end }}
# Rate limiting of unauthenticated routes. The client IP is read from
# X-Forwarded-For only behind a trusted proxy (empty = private ranges,
# which covers the ingress controller).
- name: PNEX_RATE_LIMIT
  value: {{ ternary "on" "off" .Values.api.rateLimit.enabled | quote }}
{{- with .Values.api.rateLimit.trustedProxies }}
- name: PNEX_TRUSTED_PROXIES
  value: {{ . | quote }}
{{- end }}
{{- with .Values.api.egressDenyCidrs }}
- name: PNEX_EGRESS_DENY_CIDRS
  value: {{ . | quote }}
{{- end }}
# Custom firmware IDE (user C++ compiled by the worker): off by default.
- name: PNEX_FIRMWARE_CUSTOM_ENABLED
  value: {{ .Values.customFirmware.enabled | quote }}
- name: PNEX_FIRMWARE_SANDBOX
  value: {{ .Values.customFirmware.sandbox | quote }}
{{- if include "pnex.deviceCaSource" . }}
# Root CA the firmware pins over wss (D70): the device edge's generated CA,
# else deviceCa.pem.
- name: PNEX_CA_CERT_FILE
  value: /pki/device-ca.pem
{{- end }}
# Shared secret of the device edge (X-Pnex-Edge): without it the API trusts
# no TLS / client-certificate header and refuses every device link.
- name: PNEX_EDGE_SECRET
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: edge-secret }
{{- if .Values.deviceEdge.enabled }}
# Device endpoint compiled into firmware and handed to edge agents (D158).
- name: PNEX_DEVICE_HOST
  value: {{ include "pnex.deviceHost" . | quote }}
{{- end }}
# Firmware artefacts and media both live in the object store.
- name: PNEX_STORAGE_BACKEND
  value: s3
- name: PNEX_MEDIA_BACKEND
  value: s3
{{ include "pnex.s3Location" . }}
- name: PNEX_S3_ACCESS_KEY
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: rustfs-access-key }
- name: PNEX_S3_SECRET_KEY
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: rustfs-secret-key }
- name: PNEX_PLATFORM_ADMIN_EMAILS
  value: {{ include "pnex.platformAdmins" . | quote }}
- name: PNEX_DEPLOYMENT_MODE
  value: {{ .Values.api.deploymentMode | quote }}
{{- with .Values.api.defaultOrgTier }}
- name: PNEX_DEFAULT_ORG_TIER
  value: {{ . | quote }}
{{- end }}
- name: PNEX_DEFAULT_RETENTION_DAYS
  value: {{ .Values.api.defaultRetentionDays | quote }}
# TLS is terminated by a publicly trusted edge: no private CA to pin or
# to serve on /api/v1/meta/ca.
- name: PNEX_EDGE_MODE
  value: cloud
- name: DB_MAX_CONNECTIONS
  value: {{ .Values.api.dbMaxConnections | quote }}
- name: PNEX_STITCH_MAX_CONCURRENT
  value: {{ .Values.worker.stitchMaxConcurrent | quote }}
- name: PNEX_STITCH_OUT_WIDTH
  value: {{ .Values.worker.stitchOutWidth | quote }}
{{- if .Values.browsers.obscura.enabled }}
# Platform default browser of the site recipes (D325); org endpoints must
# be public, only this one may be an in-cluster address.
# shortcut: only the obscura engine can be the default, add a switch when chrome is usable.
- name: PNEX_BROWSER_URL
  value: "http://{{ include "pnex.fullname" . }}-browser-obscura:9222"
- name: PNEX_BROWSER_TOKEN
  valueFrom:
    secretKeyRef: { name: {{ $secret }}, key: browser-cdp-token }
{{- end }}
{{- $allow := .Values.api.egressAllowHosts | default list }}
{{- if .Values.searxng.enabled }}
{{- $allow = concat (list (printf "%s-searxng" $fullname) (printf "%s-searxng.%s.svc" $fullname .Release.Namespace)) $allow }}
{{- end }}
{{- if .Values.ollama.enabled }}
{{- $allow = concat (list (printf "%s-ollama" $fullname) (printf "%s-ollama.%s.svc" $fullname .Release.Namespace) (printf "%s-ollama.%s.svc.cluster.local" $fullname .Release.Namespace)) $allow }}
{{- end }}
{{- with $allow }}
# The egress guard refuses internal names: lift it for these hosts only.
- name: PNEX_EGRESS_ALLOW_HOSTS
  value: {{ join "," . | quote }}
{{- end }}
{{- end -}}

{{- define "pnex.persistence" -}}
accessModes: ["ReadWriteOnce"]
{{- with .storageClass }}
storageClassName: {{ . }}
{{- end }}
resources:
  requests:
    storage: {{ .size }}
{{- end -}}

{{/* Pod settings of the PNeX server and builder: with OpenBao they log in
     through Kubernetes auth with their ServiceAccount token. */}}
{{- define "pnex.backendPod" -}}
{{- if .Values.openbao.enabled -}}
serviceAccountName: {{ include "pnex.fullname" . }}-backend
automountServiceAccountToken: true
{{- else -}}
{{- include "pnex.podSecurity" . -}}
{{- end -}}
{{- end -}}

{{/* Pod-level hardening shared by every workload. */}}
{{- define "pnex.podSecurity" -}}
automountServiceAccountToken: false
{{- end -}}

{{/* Container hardening for images that run as a non-root user. */}}
{{- define "pnex.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop: ["ALL"]
  seccompProfile:
    type: RuntimeDefault
{{- end -}}

{{/* Ingress annotations shared by the main and the websocket Ingress. */}}
{{- define "pnex.ingressAnnotations" -}}
{{- if not .Values.ingress.tls }}
# TLS terminated upstream (Cloudflare...): no http -> https redirect loop.
nginx.ingress.kubernetes.io/ssl-redirect: "false"
{{- end }}
# Media uploads (360 captures, firmware artefacts): the API enforces its
# own limits.
nginx.ingress.kubernetes.io/proxy-body-size: 1g
# Device + UI websockets and Rauthy SSE: long-lived, idle between frames.
nginx.ingress.kubernetes.io/proxy-read-timeout: "3600"
nginx.ingress.kubernetes.io/proxy-send-timeout: "3600"
nginx.ingress.kubernetes.io/proxy-buffering: "off"
{{- with .Values.ingress.annotations }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Device endpoint compiled into firmware (D158): deviceEdge.host, else
     devices.<publicHost>, with the Service port when it is not 443. */}}
{{- define "pnex.deviceHostname" -}}
{{- .Values.deviceEdge.host | default (printf "devices.%s" .Values.publicHost) -}}
{{- end -}}

{{- define "pnex.deviceHost" -}}
{{- $host := include "pnex.deviceHostname" . -}}
{{- $port := int .Values.deviceEdge.service.port -}}
{{- if and (ne $port 443) (not (contains ":" $host)) -}}
{{- printf "%s:%d" $host $port -}}
{{- else -}}
{{- $host -}}
{{- end -}}
{{- end -}}

{{/* Where the CA pinned by firmware comes from: "edge" (the device edge's
     generated CA), "configmap" (deviceCa.pem) or "" (none). */}}
{{- define "pnex.deviceCaSource" -}}
{{- if and .Values.deviceEdge.enabled (not .Values.deviceEdge.tls.existingSecret) -}}
edge
{{- else if .Values.deviceCa.pem -}}
configmap
{{- end -}}
{{- end -}}

{{/* Device CA volume mount (when a pinned CA exists). */}}
{{- define "pnex.deviceCaMount" -}}
{{- if include "pnex.deviceCaSource" . }}
- { name: device-ca, mountPath: /pki, readOnly: true }
{{- end }}
{{- end }}

{{/* Device CA volume (when a pinned CA exists). */}}
{{- define "pnex.deviceCaVolume" -}}
{{- $source := include "pnex.deviceCaSource" . }}
{{- if eq $source "edge" }}
- name: device-ca
  secret:
    secretName: {{ include "pnex.fullname" . }}-device-edge-tls
    items:
      - { key: ca.crt, path: device-ca.pem }
{{- else if eq $source "configmap" }}
- name: device-ca
  configMap:
    name: {{ include "pnex.fullname" . }}-device-ca
{{- end }}
{{- end }}

{{/* Object store location (credentials apart): the external S3 when
     s3.endpoint is set, else the in-cluster RustFS. */}}
{{- define "pnex.s3Location" -}}
{{- if .Values.s3.endpoint -}}
- name: PNEX_S3_ENDPOINT
  value: {{ .Values.s3.endpoint | quote }}
- name: PNEX_S3_BUCKET
  value: {{ .Values.s3.bucket | quote }}
- name: PNEX_S3_REGION
  value: {{ .Values.s3.region | quote }}
- name: PNEX_S3_PATH_STYLE
  value: {{ .Values.s3.pathStyle | quote }}
{{- else -}}
- name: PNEX_S3_ENDPOINT
  value: http://{{ include "pnex.fullname" . }}-rustfs:9000
- name: PNEX_S3_BUCKET
  value: {{ .Values.rustfs.bucket | quote }}
- name: PNEX_S3_REGION
  value: {{ .Values.rustfs.region | quote }}
- name: PNEX_S3_PATH_STYLE
  value: "true"
{{- end -}}
{{- end -}}
