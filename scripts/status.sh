#!/usr/bin/env bash
# One-screen view of the pipeline. Try: watch -n 3 ./scripts/status.sh
set -euo pipefail
CTX="${KUBE_CONTEXT:-kind-hydrator-promoter-demo}"
k() { kubectl --context "$CTX" -n argocd "$@"; }
echo "PIPELINE (proposed = on the -next branch, active = merged and deployed)"
k get promotionstrategy podinfo -o json | jq -r '
  ["ENVIRONMENT","PROPOSED","ACTIVE","ORDER GATE","HEALTH","PR"],
  (.status.environments[]? | [
    .branch,
    (.proposed.dry.sha // "-")[:7],
    (.active.dry.sha // "-")[:7],
    ([.proposed.commitStatuses[]? | select(.key=="previous-environment") | .phase][0] // "-"),
    ([.active.commitStatuses[]? | select(.key=="argocd-health") | .phase][0] // "-"),
    (if .pullRequest.id then "#\(.pullRequest.id) \(.pullRequest.state)" else "-" end)
  ]) | @tsv' | column -t -s $'\t'
echo
echo "RUNNING IN THE CLUSTER"
for env in dev staging prod; do
  kubectl --context "$CTX" -n "podinfo-$env" get deploy podinfo --ignore-not-found -o json | jq -r --arg e "$env" '
    select(.kind) | [$e, .spec.template.spec.containers[0].image,
    (if (.status.unavailableReplicas // 0) > 0 then "ROLLOUT NOT FINISHED" else "\(.status.readyReplicas // 0)/\(.spec.replicas) ready" end),
    .spec.template.spec.containers[0].env[0].value] | @tsv'
done | column -t -s $'\t'
