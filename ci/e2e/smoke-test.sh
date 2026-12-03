#!/usr/bin/env bash
# End-to-end smoke test for an installed oCIS Helm release.
#
# Waits for all workloads to become ready, then talks to oCIS through the proxy
# service to verify that the proxy, IDP, gateway, frontend and web services are
# wired together. Finally triggers every CronJob once and waits for it to
# succeed.
#
# Usage: ci/e2e/smoke-test.sh [namespace]
#
# Set ROLLOUT_ONLY=true to only wait for the workloads.

set -euo pipefail

NAMESPACE="${1:-ocis}"
TIMEOUT="${TIMEOUT:-600s}"
LOCAL_PORT="${LOCAL_PORT:-9200}"
BASE_URL="http://127.0.0.1:${LOCAL_PORT}"

log() { printf '\n==> %s\n' "$*"; }

log "Waiting for deployments in namespace ${NAMESPACE}"
kubectl -n "$NAMESPACE" rollout status deployment --timeout="$TIMEOUT"
if [ -n "$(kubectl -n "$NAMESPACE" get statefulset -o name)" ]; then
  log "Waiting for statefulsets"
  kubectl -n "$NAMESPACE" rollout status statefulset --timeout="$TIMEOUT"
fi
kubectl -n "$NAMESPACE" get pods -o wide

if [ "${ROLLOUT_ONLY:-false}" = "true" ]; then
  log "Rollout complete (ROLLOUT_ONLY=true, skipping checks)"
  exit 0
fi

log "Checking ingress"
kubectl -n "$NAMESPACE" get ingress proxy

log "Port-forwarding the proxy service"
kubectl -n "$NAMESPACE" port-forward svc/proxy "${LOCAL_PORT}:9200" >/tmp/port-forward.log 2>&1 &
PF_PID=$!
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
  if curl -fsS -o /dev/null "${BASE_URL}/status.php" 2>/dev/null; then
    break
  fi
  sleep 1
done

# check <description> <path> <jq filter that must evaluate to true>
check() {
  local description="$1" path="$2" filter="$3" body
  echo "--- ${description}: GET ${path}"
  # oCIS services start serving before all their dependencies are reachable,
  # so retry for a while before declaring failure.
  for attempt in $(seq 1 30); do
    if body="$(curl -fsS --max-time 10 "${BASE_URL}${path}")" &&
      jq -e "$filter" >/dev/null <<<"$body"; then
      echo "ok"
      return 0
    fi
    echo "attempt ${attempt} failed, retrying"
    sleep 5
  done
  echo "FAILED: ${description}"
  echo "last response: ${body:-<none>}"
  cat /tmp/port-forward.log
  return 1
}

log "Running HTTP checks"
check "status" /status.php '.installed == true and .maintenance == false'
check "OIDC discovery" /.well-known/openid-configuration '.issuer | test("^https://")'
check "web config" /config.json '.server | test("^https://")'
check "capabilities" '/ocs/v1.php/cloud/capabilities?format=json' '.ocs.meta.status == "ok" and (.ocs.data.capabilities.core | has("status"))'

log "Triggering CronJobs"
for cronjob in $(kubectl -n "$NAMESPACE" get cronjob -o jsonpath='{.items[*].metadata.name}'); do
  job="e2e-${cronjob:0:50}"
  echo "--- ${cronjob} -> job/${job}"
  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found
  kubectl -n "$NAMESPACE" create job "$job" --from="cronjob/${cronjob}"
  if ! kubectl -n "$NAMESPACE" wait --for=condition=complete "job/${job}" --timeout=300s; then
    kubectl -n "$NAMESPACE" describe "job/${job}"
    kubectl -n "$NAMESPACE" logs "job/${job}" --all-containers || true
    exit 1
  fi
  kubectl -n "$NAMESPACE" logs "job/${job}" --all-containers || true
done

log "Smoke test passed"
