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
# Environment:
#   ROLLOUT_ONLY=true      only wait for the workloads
#   MIN_CRONJOBS=<n>       fail if fewer than n CronJobs are deployed (default 1)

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
HOST="$(kubectl -n "$NAMESPACE" get ingress proxy -o jsonpath='{.spec.rules[0].host}')"
if [ -z "$HOST" ]; then
  echo "FAILED: ingress proxy has no host"
  exit 1
fi
# The chart derives every public URL from externalDomain, which is also the
# ingress host.
export EXPECTED_URL="https://${HOST}"
echo "expected public URL: ${EXPECTED_URL}"

log "Port-forwarding the proxy service"
kubectl -n "$NAMESPACE" port-forward svc/proxy "${LOCAL_PORT}:9200" >/tmp/port-forward.log 2>&1 &
PF_PID=$!
trap 'kill "$PF_PID" 2>/dev/null || true' EXIT
for i in $(seq 1 30); do
  if curl -fsS -o /dev/null "${BASE_URL}/status.php" 2>/dev/null; then
    break
  fi
  if [ "$i" -eq 30 ]; then
    echo "proxy not answering after 30s, continuing with checks"
    cat /tmp/port-forward.log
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
check "OIDC discovery" /.well-known/openid-configuration '.issuer == env.EXPECTED_URL'
check "web config" /config.json '.server == env.EXPECTED_URL'
check "capabilities" '/ocs/v1.php/cloud/capabilities?format=json' '.ocs.meta.status == "ok" and (.ocs.data.capabilities.core | has("status"))'

# wait_for_job <job> <timeout seconds>: succeeds once the Job is Complete,
# fails as soon as it is Failed or the timeout is reached. (`kubectl wait
# --for=condition=complete` would keep waiting on a Failed Job.)
wait_for_job() {
  local job="$1" timeout="$2" conditions
  for _ in $(seq 1 "$timeout"); do
    conditions="$(kubectl -n "$NAMESPACE" get "job/${job}" \
      -o jsonpath='{.status.conditions[?(@.status=="True")].type}')"
    case " ${conditions} " in
      *" Complete "*) echo "job/${job} complete"; return 0 ;;
      *" Failed "*) echo "job/${job} failed"; return 1 ;;
    esac
    sleep 1
  done
  echo "job/${job} timed out after ${timeout}s"
  return 1
}

log "Triggering CronJobs"
read -r -a cronjobs <<<"$(kubectl -n "$NAMESPACE" get cronjob -o jsonpath='{.items[*].metadata.name}')"
echo "found ${#cronjobs[@]} CronJob(s): ${cronjobs[*]:-}"
if [ "${#cronjobs[@]}" -lt "${MIN_CRONJOBS:-1}" ]; then
  echo "FAILED: expected at least ${MIN_CRONJOBS:-1} CronJob(s)"
  exit 1
fi
for cronjob in "${cronjobs[@]}"; do
  job="e2e-${cronjob:0:50}"
  echo "--- ${cronjob} -> job/${job}"
  kubectl -n "$NAMESPACE" delete job "$job" --ignore-not-found
  kubectl -n "$NAMESPACE" create job "$job" --from="cronjob/${cronjob}"
  if ! wait_for_job "$job" 300; then
    kubectl -n "$NAMESPACE" describe "job/${job}"
    kubectl -n "$NAMESPACE" logs "job/${job}" --all-containers || true
    exit 1
  fi
  kubectl -n "$NAMESPACE" logs "job/${job}" --all-containers || true
done

log "Smoke test passed"
