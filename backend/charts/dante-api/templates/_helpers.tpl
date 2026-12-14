{{/*
Expand the name of the chart.
*/}}
{{- define "dante-api.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "dante-api.fullname" -}}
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
Release namespace with optional override.
*/}}
{{- define "dante-api.namespace" -}}
{{- default .Release.Namespace .Values.namespaceOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
Chart name and version label.
*/}}
{{- define "dante-api.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "dante-api.labels" -}}
helm.sh/chart: {{ include "dante-api.chart" . }}
{{ include "dante-api.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels.
*/}}
{{- define "dante-api.selectorLabels" -}}
app.kubernetes.io/name: {{ include "dante-api.fullname" . }}
{{- end }}

{{/*
Helm test pod labels (intentionally distinct from service selector).
*/}}
{{- define "dante-api.testLabels" -}}
helm.sh/chart: {{ include "dante-api.chart" . }}
app.kubernetes.io/name: {{ include "dante-api.fullname" . | trunc 53 | trimSuffix "-" }}-helm-test
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Format a scalar cleanly.
*/}}
{{- define "dante-api.scalar" -}}
{{- if and (kindIs "float64" .) (eq (floor .) .) -}}
{{- printf "%.0f" . -}}
{{- else -}}
{{- . -}}
{{- end -}}
{{- end }}

{{/*
Container image reference (prefers immutable image.digest when provided).
*/}}
{{- define "dante-api.image" -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest }}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository (include "dante-api.scalar" .Values.image.tag) }}
{{- end -}}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "dante-api.serviceAccountName" -}}
{{- if .Values.serviceAccount.enabled }}
{{- default (include "dante-api.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Resolve a secret name from a section-specific secretName or secrets.existingSecret.
*/}}
{{- define "dante-api.secretName" -}}
{{- default .root.Values.secrets.existingSecret .specific -}}
{{- end }}
