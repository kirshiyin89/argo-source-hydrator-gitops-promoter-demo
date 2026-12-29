#!/usr/bin/env bash
# Port-forwards both UIs until you press Ctrl+C. git push uses the Gitea one.
set -euo pipefail
CTX="${KUBE_CONTEXT:-kind-hydrator-promoter-demo}"
k() { kubectl --context "$CTX" "$@"; }
PASS=$(k -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)
cat <<TXT
Gitea    https://localhost:3000/demo/podinfo-config   demo / demo-password
Argo CD  https://localhost:8080                       admin / $PASS
(Your browser will warn about the self-signed certificates. Ctrl+C to stop.)
TXT
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
kubectl --context "$CTX" -n gitea port-forward svc/gitea 3000:443 >/dev/null &
kubectl --context "$CTX" -n argocd port-forward svc/argocd-server 8080:443 >/dev/null &
wait
