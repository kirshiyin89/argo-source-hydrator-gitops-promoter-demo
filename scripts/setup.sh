#!/usr/bin/env bash
# Installs the platform: Gitea, Argo CD (with Source Hydrator), GitOps Promoter,
# and seeds the Git repository. Safe to run again.
# It does NOT create the Applications or the PromotionStrategy: those are the demo.
set -euo pipefail
cd "$(dirname "$0")/.."

CTX="${KUBE_CONTEXT:-kind-hydrator-promoter-demo}"
HOST=gitea.gitea.svc.cluster.local
REPO_URL="https://$HOST/demo/podinfo-config.git"
k() { kubectl --context "$CTX" "$@"; }
step() { printf '\n==> %s\n' "$*"; }

step "Using context $CTX"
k get nodes

step "Creating a local CA and a certificate for Gitea (./certs)"
mkdir -p certs
if [[ ! -f certs/tls.crt ]]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=demo-ca" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout certs/ca.key -out certs/ca.crt 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$HOST" \
    -keyout certs/tls.key -out certs/tls.csr 2>/dev/null
  openssl x509 -req -in certs/tls.csr -CA certs/ca.crt -CAkey certs/ca.key -CAcreateserial \
    -days 365 -out certs/tls.crt \
    -extfile <(printf 'subjectAltName=DNS:%s,DNS:localhost\nextendedKeyUsage=serverAuth\n' "$HOST") 2>/dev/null
fi

for ns in gitea argocd promoter-system; do
  k create namespace "$ns" --dry-run=client -o yaml | k apply -f -
done
k -n gitea create secret tls gitea-tls --cert=certs/tls.crt --key=certs/tls.key \
  --dry-run=client -o yaml | k apply -f -
k -n promoter-system create configmap gitea-ca --from-file=ca.crt=certs/ca.crt \
  --dry-run=client -o yaml | k apply -f -

step "Installing Gitea, Argo CD and GitOps Promoter"
k apply -f manifests/1-gitea
# Server-side apply: some CRDs are too big for client-side apply.
k apply --server-side --force-conflicts -k manifests/2-argocd >/dev/null
# Applied twice if needed: the bundle holds a CRD and an object of that kind.
for attempt in 1 2 3 4 5; do
  k apply --server-side --force-conflicts -k manifests/3-promoter >/dev/null 2>certs/apply.log && break
  [[ $attempt == 5 ]] && { cat certs/apply.log; exit 1; }
  sleep 3
done
# Let Argo CD trust Gitea's certificate too.
k -n argocd create configmap argocd-tls-certs-cm --from-file="$HOST=certs/ca.crt" \
  --dry-run=client -o yaml | k apply --server-side --force-conflicts -f -

step "Waiting for everything to start"
pids=()
for ns in gitea argocd promoter-system; do
  k -n "$ns" rollout status deployment --timeout=400s & pids+=($!)
done
k -n argocd rollout status statefulset --timeout=400s & pids+=($!)
for p in "${pids[@]}"; do wait "$p"; done

step "Creating the Gitea user, token and repository"
gitea() { k -n gitea exec deploy/gitea -- gitea "$@"; }
if ! gitea admin user list | awk '{print $2}' | grep -qx demo; then
  gitea admin user create --username demo --password demo-password \
    --email demo@example.com --admin --must-change-password=false
fi
if ! k -n argocd get secret gitea-token >/dev/null 2>&1; then
  TOKEN=$(gitea admin user generate-access-token --username demo --raw \
    --token-name "demo-$(date +%s)" --scopes write:repository,write:user | tail -1)
  k -n argocd create secret generic gitea-token --from-literal=token="$TOKEN"
fi
TOKEN=$(k -n argocd get secret gitea-token -o jsonpath='{.data.token}' | base64 -d)

# Argo CD wants separate credentials for reading and for pushing hydrated YAML.
for kind in repository repository-write; do
  k apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: podinfo-config-$kind
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: $kind
stringData:
  type: git
  url: $REPO_URL
  username: demo
  password: $TOKEN
YAML
done

# Plain kubectl, not k(): the PID must be kubectl itself so the trap can stop it.
kubectl --context "$CTX" -n gitea port-forward svc/gitea 13000:443 >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null || true' EXIT
api() { curl -sS --cacert certs/ca.crt -H "Authorization: token $TOKEN" -H 'Content-Type: application/json' "$@"; }
for _ in $(seq 30); do api -f -o /dev/null https://localhost:13000/api/healthz 2>/dev/null && break; sleep 1; done

if ! api -f -o /dev/null https://localhost:13000/api/v1/repos/demo/podinfo-config 2>/dev/null; then
  api -f -o /dev/null -d '{"name":"podinfo-config","default_branch":"main"}' https://localhost:13000/api/v1/user/repos
fi
# Important: Gitea deletes a PR branch after merging it by default, but the
# environment/*-next branches are long-lived. If one disappears, promotion stops.
# (On GitHub, the same setting is "Automatically delete head branches".)
api -f -o /dev/null -X PATCH -d '{"default_delete_branch_after_merge":false}' \
  https://localhost:13000/api/v1/repos/demo/podinfo-config
# Auto-merge respects the promoter's gates, but a person clicking "Merge" would
# not. Branch protection makes the order gate mandatory for the prod PR too.
if ! api -f -o /dev/null https://localhost:13000/api/v1/repos/demo/podinfo-config/branch_protections/environment%2Fprod 2>/dev/null; then
  api -f -o /dev/null -d '{"rule_name":"environment/prod","enable_push":true,"enable_status_check":true,
    "status_check_contexts":["previous-environment"],"block_admin_merge_override":true}' \
    https://localhost:13000/api/v1/repos/demo/podinfo-config/branch_protections
fi
if [[ ! -d work/podinfo-config ]]; then
  mkdir -p work
  cp -r config-repo work/podinfo-config
  (
    cd work/podinfo-config
    git init -q -b main
    git config user.name "Demo Developer"
    git config user.email demo@example.com
    git config commit.gpgsign false
    git config http.sslCAInfo "$OLDPWD/certs/ca.crt"
    git remote add origin https://demo:demo-password@localhost:3000/demo/podinfo-config.git
    git add . && git commit -qm "Add podinfo chart"
    git config branch.main.remote origin && git config branch.main.merge refs/heads/main
  )
fi
git -C work/podinfo-config push -q https://demo:demo-password@localhost:13000/demo/podinfo-config.git main

step "Done. Next: ./scripts/open-uis.sh in a second terminal, then follow README.md"
