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
ollama      backup LLM (Qwen 2.5 7B) for natural-language queries when Portkey fails;
            1 GPU, 20Gi SSD volume for the model

jobs/ingest       enqueue datasets for the worker to ingest
jobs/stratyper    find the semantic types of columns of all datasets (StraTyper, Gemini via Portkey);
                  work volume stratyper-work (10Gi)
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
| Logs | `make logs C=backend` (or `worker`, `frontend`, `opensearch`, `minio`, `redis`, `ollama`) |
| Ingest more data | `make ingest LIMIT=10` (capped at 3 portals × 4 datasets by `development_safeguards`) |
| Ingest beyond the cap | `make ingest LIMIT=50 PORTALS=1 SAFEGUARDS=off` (50 datasets from NYC Open Data). Without `PORTALS`, `SAFEGUARDS=off` crawls all ~60 portals. |
| Profile every row | `make ingest LIMIT=20 PORTALS=1 SAFEGUARDS=off FULL=on`: downloads and profiles each whole dataset instead of a 500-row sample, and re-profiles datasets indexed from a sample. Much slower; off unless `FULL=on`. Downloads go to the worker's `/tmp` volume (50Gi, `k8s/worker.yaml`). |
| Small datasets first | `make ingest LIMIT=3000 PORTALS=1 SAFEGUARDS=off FULL=on MAXSIZE=1`: every NYC table (~2,400) estimated under 1 GB, profiled in full, smallest first. Run it again without `MAXSIZE` later to add the big ones; datasets already indexed are skipped. |
| Semantic types of columns | `make stratyper`, then `make logs C=stratyper`: runs StraTyper on every dataset in the index (hours: one LLM request at a time) and applies the types when done, replacing the previous run. Settings to tune (LLM, grouping threshold) are in `jobs/stratyper/job.yaml`. If the pod stops, the Job retries and continues from the saved results. |
| Copy the catalog to your machine | `make download-catalog`, then in the app repo `docker exec -i auctus-backend python3 catalog_snapshot.py load - < auctus-catalog.tar.gz`: the search documents (with embeddings), profiles, semantic types and portals, as the site shows them (~60 MB, read-only on the cluster). See the app's [Contributing](https://vida-nyu.github.io/auctus_v2/contributing/) page. |
| Restart a component | `kubectl -n auctus-v2 rollout restart deployment/worker` |
| Query OpenSearch directly | `kubectl -n auctus-v2 port-forward svc/opensearch 9200` → `curl localhost:9200/auctus_catalog_master/_count` |
| MinIO console | `kubectl -n auctus-v2 port-forward svc/minio 9001` → http://localhost:9001 |
| Change a setting | edit `k8s/config.yaml`, `make deploy`, then `kubectl -n auctus-v2 rollout restart deployment/backend deployment/worker` |

## Catalog versions: trying new profiles and descriptions

The data the site shows is a **catalog version**: one OpenSearch index (search
documents) plus one MinIO bucket (the full profile of each dataset). The ingest
pipeline writes the version called `master`. Anyone working on the profiler or
on AutoDDG can upload their own version and point the site at it. They don't
need to redeploy Auctus or re-run the ingest.

```bash
make versions                                          # list versions, and which one the site serves
make export  V=master      DIR=./catalog-master        # download a version (also a backup)
make publish V=profiler-v2 DIR=./catalog-profiler-v2   # upload a folder as a new version (not live yet)
make use-version V=profiler-v2                         # the site now shows profiler-v2 (~30 s backend restart)
make use-version V=master                              # back to the original
make delete-version V=profiler-v2                      # remove a version you no longer need
```

**Typical workflow for a collaborator** (needs `kubectl` access to the `auctus-v2`
namespace; see Prerequisites):

1. `make export V=master DIR=./base` to get the current profiles as a starting point.
2. Regenerate the profiles and/or descriptions with your improved tool and write
   them to a new folder in the same format (below).
3. `make publish V=<name> DIR=<folder>`. Add `REPLACE=1` to overwrite your own
   earlier upload with the same name.
4. `make use-version V=<name>` and look at https://auctus-v2.users.hsrn.nyu.edu.
   Switch back with `make use-version V=master` when done.

**Folder format.** It's the same JSON the worker stores in MinIO, one file per
dataset:

```
<folder>/
  manifest.json                  # written by export; ignored by publish
  profiles/<dataset_id>_profile.json
```

Each profile must contain `id`, `title`, `domain` and `provider`. The file name
must be `<id>_profile.json`. Everything else is the normal profile:
`description`, `autoddg_description`, `autoddg_search_description`,
`profiler_metadata`, `spatial_coverage`, `temporal_coverage`, `types`, and so on.
`publish` checks every file first and uploads nothing if any is invalid.
It then uploads the profiles unchanged and builds the search documents and
embeddings from them with the app's own code, so you never write OpenSearch
documents yourself.

**Rules and notes**

- Version names use lowercase letters, digits and hyphens, e.g. `profiler-v2` or
  `autoddg-prompt-b`. They become `auctus_catalog_<name>` and `auctus-profiles-<name>`.
- `master` can't be published to or deleted. To restore a backup, publish it
  under a new name (e.g. `restore-2026-12-04`) and `use-version` it.
- Everyone shares one site, so tell the team before you switch it.
- `make deploy` doesn't change which version is served. That choice lives in the
  `auctus-v2-active-version` ConfigMap, outside `k8s/`.
- Only the website follows `use-version`. `make ingest` and `make reset-index`
  always work on `master`.
- The list of portals (`auctus_portals_metadata`) is shared by all versions.
- Requires app images from the commit that added `catalog_versions.py` or later.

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
