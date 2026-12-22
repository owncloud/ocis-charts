{{/*
Credentials for the internal NATS server. The nats service requires them from
each client. All NATS clients use them: events, caches, persistent stores, and
the service registry. An external NATS server has its own credentials.
*/}}
{{- define "ocis.natsAuth" -}}
{{- if not .Values.messagingSystem.external.enabled -}}
- name: OCIS_NATS_AUTH_USERNAME
  valueFrom:
    secretKeyRef:
      name: {{ include "secrets.natsAuthSecret" . }}
      key: nats-username
- name: OCIS_NATS_AUTH_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "secrets.natsAuthSecret" . }}
      key: nats-password
{{- end }}
{{- end -}}
