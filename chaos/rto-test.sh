#!/usr/bin/env bash
# Measures dashboard replica recovery on the dedicated local Minikube profile.
set -euo pipefail

context=guardian
namespace=guardian
deployment=dashboard-api
scenario=${1:-pod}
kubectl_local=(kubectl --context "$context" --namespace "$namespace" --request-timeout=10s)
node=""

cleanup() {
  if [[ -n "$node" ]]; then
    "${kubectl_local[@]}" uncordon "$node"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "$scenario" in
  pod|node) ;;
  *) echo "Usage: $0 [pod|node]" >&2; exit 2 ;;
esac
minikube status -p "$context" >/dev/null
desired=$("${kubectl_local[@]}" get deployment "$deployment" -o jsonpath='{.spec.replicas}')
if (( desired < 2 )); then
  echo "The recovery test requires at least two dashboard replicas." >&2
  exit 1
fi

"${kubectl_local[@]}" rollout status "deployment/$deployment" --timeout=60s
pod=$("${kubectl_local[@]}" get pods -l "app=$deployment" \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')

if [[ "$scenario" == node ]]; then
  nodes_ready=$("${kubectl_local[@]}" get nodes --no-headers | awk '$2 == "Ready" {n++} END {print n+0}')
  if (( nodes_ready < 2 )); then
    echo "The node scenario requires at least two schedulable Minikube nodes." >&2
    exit 1
  fi
  target=$("${kubectl_local[@]}" get pods -l "app=$deployment" -o json |
    python3 -c 'import collections,json,sys
pods = json.load(sys.stdin)["items"]
counts = collections.Counter(pod["spec"]["nodeName"] for pod in pods if not pod["metadata"].get("deletionTimestamp"))
print(min(counts, key=counts.get))')
  node="$target"
  limit=90
else
  limit=30
fi

start=$SECONDS
if [[ "$scenario" == node ]]; then
  "${kubectl_local[@]}" cordon "$node"
  "${kubectl_local[@]}" drain "$node" --ignore-daemonsets --pod-selector="app=$deployment" --timeout=90s
else
  "${kubectl_local[@]}" delete pod "$pod" --wait=false
fi

deadline=$((start + limit))
while (( SECONDS <= deadline )); do
  ready=$("${kubectl_local[@]}" get pods -l "app=$deployment" -o json |
    python3 -c 'import json,sys
pods = json.load(sys.stdin)["items"]
print(sum(
    (pod["metadata"]["name"] != sys.argv[1] if not sys.argv[2] else pod["spec"].get("nodeName") != sys.argv[2])
    and not pod["metadata"].get("deletionTimestamp")
    and any(c["type"] == "Ready" and c["status"] == "True" for c in pod["status"].get("conditions", []))
    for pod in pods
))' "$pod" "$node")
  if (( ready >= desired )); then
    printf '%s replica recovery: %ss (target ≤%ss)\n' "$scenario" "$((SECONDS - start))" "$limit"
    exit 0
  fi
  sleep 1
done
printf '%s replica recovery exceeded %ss\n' "$scenario" "$limit" >&2
exit 1
