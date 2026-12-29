# Argo CD Source Hydrator + GitOps Promoter, on a laptop

One app, three environments, one kind cluster. You change one line in Git and
watch it move from dev to staging to prod, with a pull request at every step.

## The two problems

**1. "What will this change actually deploy?"**
You review a one-line change to `values.yaml`, but the cluster runs the output of
Helm. The reviewer has to imagine the result.
The **Source Hydrator** (part of Argo CD) renders the chart and commits the plain
YAML to a branch per environment. The diff you review is what gets deployed.

**2. "How does the change get from dev to prod?"**
Argo CD syncs Git to clusters. It has no idea that staging comes after dev.
Teams fill the gap with CI scripts or by copying tags between files.
**GitOps Promoter** opens a pull request per environment and merges each one only
when the previous environment runs the same change and is healthy.

| | Source Hydrator | GitOps Promoter |
|---|---|---|
| Question it answers | *What* gets deployed? | *When* does it get deployed? |
| Reads | `main` (Helm chart) | `environment/*-next` branches, app health |
| Writes | `environment/*-next` branches | Pull requests and merges |
| Never does | Merge anything | Render anything |

They meet in Git, on the `-next` branches:

```mermaid
flowchart LR
  dev([You]) -->|push| main[main<br/>Helm chart]
  main -->|Hydrator renders| dn[environment/dev-next]
  main -->|Hydrator renders| sn[environment/staging-next]
  main -->|Hydrator renders| pn[environment/prod-next]
  dn -->|Promoter: PR, auto-merge| d[environment/dev]
  sn -->|Promoter: PR, waits for dev| s[environment/staging]
  pn -->|Promoter: PR, waits for staging<br/>and for you| p[environment/prod]
  d -->|Argo CD syncs| cd[podinfo-dev]
  s -->|Argo CD syncs| cs[podinfo-staging]
  p -->|Argo CD syncs| cp[podinfo-prod]
```

`environment/dev-next` means "proposed for dev". `environment/dev` means "running in dev".

## What is in this folder

```
config-repo/              the Git repository a developer works in (Helm chart)
manifests/1-gitea         a small Git server, so you need no GitHub account
manifests/2-argocd        Argo CD with the Source Hydrator enabled
manifests/3-promoter      GitOps Promoter
manifests/4-applications  the hydrator half of the demo   <- read this
manifests/5-promotion     the promoter half of the demo   <- read this
scripts/                  setup, open-uis, status, reset
```

## Step 0: Set up

Needs `kubectl`, `kind`, `git`, `jq`, `openssl`, and a cluster:

```bash
kind create cluster --name hydrator-promoter-demo   # skip if you have it
./scripts/setup.sh                                  # Gitea, Argo CD, Promoter
./scripts/open-uis.sh                               # second terminal, keep it open
watch -n 3 ./scripts/status.sh                      # third terminal, optional
```

`setup.sh` also clones the config repository to `work/podinfo-config`.

## Step 1: The hydrator alone

```bash
kubectl apply -f manifests/4-applications
```

The three Applications differ only in their values file and their branches:

```yaml
sourceHydrator:
  drySource:                 # what people edit
    path: chart
    targetRevision: main
    helm: { releaseName: podinfo, valueFiles: [values-dev.yaml] }
  hydrateTo:                 # where the rendered YAML is pushed
    targetBranch: environment/dev-next
  syncSource:                # what Argo CD deploys
    targetBranch: environment/dev
    path: podinfo
```

After a few seconds, look at the plain YAML the hydrator made for prod:

```bash
cd work/podinfo-config
git fetch
git show origin/environment/prod-next:podinfo/manifest.yaml
git show origin/environment/prod-next:hydrator.metadata    # which commit it came from
cd ../..
```

But nothing is deployed. Ask Argo CD why:

```bash
kubectl -n argocd get application podinfo-dev -o jsonpath='{.status.conditions[0].message}'
```

> app path does not exist - **waiting for an external process to update
> environment/dev from environment/dev-next**

That external process is the promoter.

## Step 2: Add the promoter

```bash
kubectl apply -f manifests/5-promotion
```

The pipeline is one resource:

```yaml
kind: PromotionStrategy
spec:
  environments:
    - branch: environment/dev
      autoMerge: true
    - branch: environment/staging
      autoMerge: true
    - branch: environment/prod
      autoMerge: false          # a human merges this one
  activeCommitStatuses:
    - key: argocd-health        # "good" means healthy in Argo CD
  orderCommitStatusRef:         # one environment after the other
    kind: DependentsSuccessfulCommitStatus
    name: podinfo
```

In about 90 seconds dev deploys, then staging, then it stops:

```
ENVIRONMENT          PROPOSED  ACTIVE   ORDER GATE  HEALTH   PR
environment/dev      8b049cb   8b049cb  success     success  #1 merged
environment/staging  8b049cb   8b049cb  success     success  #2 merged
environment/prod     8b049cb   -        success     pending  #3 open
```

The prod gate is green and the pull request waits for you. Open
<https://localhost:3000/demo/podinfo-config/pulls>, look at the diff and merge it.
Prod is running about 30 seconds later. (PR numbers can differ on your machine.)

## Step 3: Ship a new version

```bash
cd work/podinfo-config
sed -i 's/tag: 7.0.0/tag: 7.1.0/; s/version one/version two/' chart/values.yaml
git commit -am "Upgrade podinfo to 7.1.0" && git push
cd ../..
```

One commit gives three pull requests. Compare the prod PR in Gitea with your
commit: it shows the final Deployment, with prod's own message and image.
Wait until the prod order gate is `success`, then merge it.

## Step 4: Ship a broken version

An image tag that does not exist:

```bash
cd work/podinfo-config
sed -i 's/tag: 7.1.0/tag: 7.1.0-oops/' chart/values.yaml
git commit -am "Upgrade podinfo (with a typo in the tag)" && git push
cd ../..
```

Dev takes the change and gets stuck. Staging and prod never see it:

```
ENVIRONMENT          PROPOSED  ACTIVE   ORDER GATE  HEALTH   PR
environment/dev      bd0a0ce   bd0a0ce  success     pending  #7 merged
environment/staging  bd0a0ce   936e68c  pending     success  #9 open
environment/prod     bd0a0ce   936e68c  pending     success  #8 open
```

Try to merge the prod PR anyway. Gitea refuses, and shows the reason:
*Waiting for "environment/staging" to be promoted*.

The fix is ordinary Git, and it travels the same road:

```bash
cd work/podinfo-config && git revert --no-edit HEAD && git push && cd ../..
```

## Step 5: Change only prod

```bash
cd work/podinfo-config
sed -i 's/replicas: 3/replicas: 4/' chart/values-prod.yaml
git commit -am "Scale prod to 4 replicas" && git push
cd ../..
```

Only `environment/prod-next` gets a new commit. The rendered YAML for dev and
staging did not change, so there is nothing to promote there. The prod PR diff is
`replicas: 3` to `replicas: 4`.

## Start again, or clean up

```bash
./scripts/reset.sh                                  # back to step 1; deletes work/
kind delete cluster --name hydrator-promoter-demo   # remove everything
```

## Good to know

- **Do not auto-delete merged branches.** The `-next` branches live forever. Gitea
  deletes PR branches after a merge by default, and promotion then stops with
  `couldn't find remote ref refs/heads/environment/dev-next`. `setup.sh` turns
  this off. The GitHub setting is "Automatically delete head branches".
- **Gates bind the promoter, not people.** Without branch protection anyone can
  merge the prod PR early. `setup.sh` makes `previous-environment` a required
  check on `environment/prod`.
- **The `-next` suffix is fixed** in GitOps Promoter. `hydrateTo` must use it.
- **Never hydrate secrets.** The rendered YAML is committed to Git. Use something
  like External Secrets instead.
- **Polling is for the demo.** Both tools poll every 15 to 20 seconds here. In
  production, keep the default intervals and use webhooks.
- **Links in PR descriptions** use Gitea's in-cluster address. Replace
  `gitea.gitea.svc.cluster.local` with `localhost:3000` to open them.
- **Maturity.** The Source Hydrator is beta since Argo CD 3.5, and GitOps Promoter
  is still pre-1.0. Versions used here: Argo CD 3.6.7, GitOps Promoter 0.51.0.
- **Local only.** `demo` / `demo-password` and the self-signed certificate are fine
  on a laptop and nowhere else.
- **Optional dashboard.** Download the `gitops-promoter` CLI from its
  [releases](https://github.com/argoproj-labs/gitops-promoter/releases), then run
  `gitops-promoter dashboard --port 9000 --context kind-hydrator-promoter-demo`.
