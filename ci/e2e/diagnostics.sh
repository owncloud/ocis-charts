#!/usr/bin/env bash
# Dumps cluster state for debugging a failed e2e run.
#
# Usage: ci/e2e/diagnostics.sh [namespace]

set -uo pipefail

NAMESPACE="${1:-ocis}"

section() { printf '\n::group::%s\n' "$*"; }
endsection() { printf '::endgroup::\n'; }

section "helm releases"
helm list -A
endsection

section "resources in ${NAMESPACE}"
kubectl -n "$NAMESPACE" get all,pvc,ingress,secrets,configmaps -o wide
endsection

section "events in ${NAMESPACE}"
kubectl -n "$NAMESPACE" get events --sort-by=.lastTimestamp
endsection

section "nodes"
kubectl describe nodes
endsection

for pod in $(kubectl -n "$NAMESPACE" get pods -o jsonpath='{.items[*].metadata.name}'); do
  section "pod ${pod}"
  kubectl -n "$NAMESPACE" describe pod "$pod"
  kubectl -n "$NAMESPACE" logs "$pod" --all-containers --tail=500 || true
  kubectl -n "$NAMESPACE" logs "$pod" --all-containers --previous --tail=200 2>/dev/null || true
  endsection
done
