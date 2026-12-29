#!/usr/bin/env bash
# Back to the start of the demo: removes the Applications, the promotion
# resources, the podinfo-* namespaces, the Gitea repository and work/, then
# seeds a fresh repository. Gitea, Argo CD and the promoter stay installed.
set -euo pipefail
cd "$(dirname "$0")/.."
CTX="${KUBE_CONTEXT:-kind-hydrator-promoter-demo}"
k() { kubectl --context "$CTX" "$@"; }

# Strategy first: cleaning up its pull requests still needs the Git connection.
k delete -f manifests/5-promotion/2-promotion-strategy.yaml --ignore-not-found --timeout=90s
k -n argocd wait --for=delete changetransferpolicy,pullrequests.promoter.argoproj.io --all --timeout=90s
k delete -f manifests/5-promotion/1-git-connection.yaml --ignore-not-found --timeout=90s
k delete -f manifests/4-applications --ignore-not-found
k delete namespace podinfo-dev podinfo-staging podinfo-prod --ignore-not-found

TOKEN=$(k -n argocd get secret gitea-token -o jsonpath='{.data.token}' | base64 -d)
k -n gitea exec deploy/gitea -- curl -sk -o /dev/null -X DELETE \
  -H "Authorization: token $TOKEN" https://localhost:3000/api/v1/repos/demo/podinfo-config
rm -rf work
# Argo CD caches Git data and rendered manifests; start clean.
k -n argocd rollout restart deployment argocd-redis argocd-repo-server
k -n argocd rollout status deployment argocd-redis argocd-repo-server --timeout=120s
./scripts/setup.sh
