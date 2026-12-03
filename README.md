# Auctus v2 — HSRN deployment

Kubernetes config for running [Auctus v2](https://github.com/VIDA-NYU/auctus_v2) on the
[NYU HSRN cluster](https://k8s-docs.hsrn.nyu.edu/) at **https://auctus-v2.users.hsrn.nyu.edu**
(NYU network / VPN only).

This repo contains **no application code**. The `auctus_v2` repo builds the images
(`ghcr.io/vida-nyu/auctus-v2-{backend,worker,frontend}`) on every push to `main`; this
repo decides which image tag runs on the cluster. Deploying a new version = change the
tag and apply.

## What runs

```
https://auctus-v2.users.hsrn.nyu.edu      (HAProxy ingress, TLS by HSRN)
   ├── /api/*  → backend   FastAPI (ingress strips the /api prefix)
   └── /*      → frontend  nginx + React

worker      ARQ ingestion worker (profiling + AutoDDG descriptions)
opensearch  search index           StatefulSet, 20Gi SSD volume
minio       dataset profiles       StatefulSet, 50Gi HDD volume
redis       ingestion job queue    no volume

jobs/ingest       enqueue datasets for the worker to ingest
jobs/init-index   ⚠️ drop & recreate the search index
```

| File | What it is |
|---|---|
| `k8s/kustomization.yaml` | List of resources + **the image tags** |
| `k8s/config.yaml` | Non-secret settings (service hostnames, ports, search defaults) |
| `k8s/*.yaml` | One file per component (Service + Deployment/StatefulSet) |
| `k8s/ingress.yaml` | Public hostname and `/api` routing |
| `jobs/*/` | One-off jobs, run through the Makefile |
| `secrets.example.env` | Template for the Secret (the real `secrets.env` is git-ignored) |

## Prerequisites

- `kubectl` set up for HSRN ([get-started guide](https://k8s-docs.hsrn.nyu.edu/get-started/))
  with access to the **`auctus-v2`** namespace. Everything here targets that namespace
  explicitly (`namespace:` in the kustomizations, `NS` in the Makefile), whatever your
  kubectl context's default is. Optionally make it your default too:
  `kubectl config set-context --current --namespace auctus-v2`
- On the NYU network or VPN.
- The three `auctus-v2-*` GHCR packages are **public** (GitHub → VIDA-NYU → Packages →
  package settings), or add an image pull secret.

Check access: `make check` → `yes` and a (possibly empty) pod list.

## First-time install

```bash
# 1. Secret (Portkey API key + MinIO credentials)
cp secrets.example.env secrets.env      # edit the values
make secrets

# 2. Pick the image tag to deploy — a sha-xxxxxxx tag from the auctus_v2 build
#    (GitHub → auctus_v2 → Actions → "Build & Publish Images", or the package page)
make set-tag TAG=sha-1a2b3c4

# 3. Deploy everything
make deploy
make status          # wait until all pods are Running and READY

# 4. Load data (LIMIT = max datasets per portal; 1 is a quick smoke test)
make ingest LIMIT=1
make logs C=worker   # watch the worker profile and describe each dataset
```

Then open https://auctus-v2.users.hsrn.nyu.edu.

The backend creates the search indexes on startup, so there is no separate
init step. `make reset-index` is only for wiping the index (e.g. after a mapping change).

## Deploy a new version

```bash
make set-tag TAG=sha-<new>
make deploy
git commit -am "deploy sha-<new>" && git push
```

Rollback: `git revert` that commit, then `make deploy`.

Commit every tag change so this repo always reflects what is running.

## Day-to-day

| Task | Command |
|---|---|
| What's running | `make status` |
| Logs | `make logs C=backend` (or `worker`, `frontend`, `opensearch`, `minio`, `redis`) |
| Ingest more data | `make ingest LIMIT=10` |
| Restart a component | `kubectl -n auctus-v2 rollout restart deployment/worker` |
| Query OpenSearch directly | `kubectl -n auctus-v2 port-forward svc/opensearch 9200` → `curl localhost:9200/auctus_catalog_master/_count` |
| MinIO console | `kubectl -n auctus-v2 port-forward svc/minio 9001` → http://localhost:9001 |
| Change a setting | edit `k8s/config.yaml`, `make deploy`, then `kubectl -n auctus-v2 rollout restart deployment/backend deployment/worker` |

## MinIO image

MinIO no longer publishes free community images (`minio/minio` on Docker Hub and Quay
refuse pulls). `k8s/minio.yaml` uses **Chainguard's build of MinIO from source**
(`cgr.dev/chainguard/minio`, currently RELEASE.2026-11-23T00-10-37Z), pinned by digest because Chainguard's
free tier only publishes a moving `latest` tag. The auctus_v2 compose files use the same
digest.

To update MinIO, look up the current digest and replace it in `k8s/minio.yaml` (and in
the auctus_v2 compose files):

```bash
docker buildx imagetools inspect cgr.dev/chainguard/minio:latest   # "Digest:" line
```

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `ImagePullBackOff` | GHCR package is private, or tag doesn't exist (`sha-CHANGEME`?) |
| `exec format error` | Image built for arm64 — use the CI images (they are `linux/amd64`) |
| Pod `Pending` | PVC can't bind (check `make status`) or not enough quota for the requests |
| Backend stuck in `Init` | Waiting for OpenSearch — check `make logs C=opensearch` |
| OpenSearch `OOMKilled` | Raise the memory limit in `k8s/opensearch.yaml` (keep heap ≈ half of it) |
| Worker `OOMKilled` | A large dataset — raise the worker memory limit |
| Search works but no AutoDDG descriptions | `PORTKEY_API_KEY` missing/wrong in the Secret |
| URL unreachable / 403 | Not on NYU network or VPN |
| `kubectl` hangs at login | The HSRN sign-in redirects to `localhost:8000`. If the local Auctus stack is running, its backend holds that port: `docker stop auctus-backend`, sign in, then `docker start auctus-backend` |
