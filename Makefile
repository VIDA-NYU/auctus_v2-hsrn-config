# Auctus v2 on HSRN.
#
# Every target runs in namespace $(NS), regardless of kubectl's current context
# namespace. NS must match the `namespace:` in k8s/ and jobs/*/kustomization.yaml.
NS ?= auctus-v2
KUBECTL = kubectl -n $(NS)

.PHONY: help check secrets deploy status set-tag ingest stratyper reset-index logs \
        versions export publish use-version delete-version download-catalog

help:
	@grep -E '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | awk -F':.*?## ' '{printf "  %-15s %s\n", $$1, $$2}'

check: ## Verify cluster login and permissions in $(NS)
	$(KUBECTL) auth can-i create statefulsets
	$(KUBECTL) get pods

secrets: ## Create/update the auctus-v2-secrets Secret from secrets.env
	$(KUBECTL) create secret generic auctus-v2-secrets --from-env-file=secrets.env \
	  --dry-run=client -o yaml | $(KUBECTL) apply -f -

deploy: ## Apply the whole stack (k8s/)
	$(KUBECTL) apply -k k8s/

status: ## Show pods, services, ingress, volumes and jobs
	$(KUBECTL) get pods,svc,ingress,pvc,jobs -l app.kubernetes.io/part-of=auctus-v2

set-tag: ## Set the image tag everywhere, e.g. make set-tag TAG=sha-1a2b3c4
	@test -n "$(TAG)" || (echo "usage: make set-tag TAG=sha-xxxxxxx" && exit 1)
	sed -i.bak -E 's/^( +newTag: ).*/\1$(TAG)/' k8s/kustomization.yaml jobs/*/kustomization.yaml
	rm -f k8s/kustomization.yaml.bak jobs/*/kustomization.yaml.bak
	@grep -n newTag k8s/kustomization.yaml jobs/*/kustomization.yaml

# LIMIT      max datasets per portal (default 10)
# PORTALS    max portals per provider, in registry order (NYC Open Data first)
# SAFEGUARDS off = ignore development_safeguards in config.json for this run
#            (otherwise it caps runs at 3 portals x 4 datasets)
# FULL       on = download and profile every row of each dataset (--full-dataset),
#            and re-profile datasets indexed from a sample. Off by default: much
#            slower, so it has to be asked for on each run. Full runs queue the
#            smallest datasets first.
# MAXSIZE    with FULL=on: leave out datasets estimated above MAXSIZE GB
#            (--max-size-gb), for a later run without it, e.g. MAXSIZE=1
LIMIT ?= 10
INGEST_ARGS = $(LIMIT)$(if $(PORTALS), --max-portals $(PORTALS))$(if $(filter off,$(SAFEGUARDS)), --no-safeguards)$(if $(filter on,$(FULL)), --full-dataset)$(if $(MAXSIZE), --max-size-gb $(MAXSIZE))
ingest: ## Run ingestion, e.g. make ingest LIMIT=1, or LIMIT=50 PORTALS=1 SAFEGUARDS=off [FULL=on [MAXSIZE=1]]
	@echo "$(LIMIT)" | grep -Eq '^[1-9][0-9]*$$' || (echo "LIMIT must be a positive number" && exit 1)
	@test -z "$(PORTALS)" || echo "$(PORTALS)" | grep -Eq '^[1-9][0-9]*$$' || (echo "PORTALS must be a positive number" && exit 1)
	@test -z "$(SAFEGUARDS)" || [ "$(SAFEGUARDS)" = off ] || [ "$(SAFEGUARDS)" = on ] || (echo "SAFEGUARDS must be on or off" && exit 1)
	@test -z "$(FULL)" || [ "$(FULL)" = off ] || [ "$(FULL)" = on ] || (echo "FULL must be on or off" && exit 1)
	@test -z "$(MAXSIZE)" || echo "$(MAXSIZE)" | grep -Eq '^[0-9]+([.][0-9]+)?$$' || (echo "MAXSIZE must be a number of GB, e.g. 1 or 0.5" && exit 1)
	@test -z "$(MAXSIZE)" || [ "$(FULL)" = on ] || (echo "MAXSIZE needs FULL=on" && exit 1)
	-$(KUBECTL) delete job ingest --ignore-not-found
	kubectl kustomize jobs/ingest | sed -E 's/^( +value: )"10"$$/\1"$(INGEST_ARGS)"/' | $(KUBECTL) apply -f -
	@# Queuing a whole portal (LIMIT=3000) takes a while: full runs first estimate every dataset's size.
	$(KUBECTL) wait --for=condition=complete job/ingest --timeout=2h && $(KUBECTL) logs job/ingest --tail=20

stratyper: ## Find the semantic types of columns of all datasets (hours; settings in jobs/stratyper/job.yaml)
	@# A previous run's Job is replaced; its volume (stratyper-work) is kept, so a
	@# run that stopped continues and a finished one starts afresh.
	-$(KUBECTL) delete job stratyper --ignore-not-found
	$(KUBECTL) apply -k jobs/stratyper
	@echo "StraTyper started. It runs for hours and applies the types when done."
	@echo "Follow it with: make logs C=stratyper"

reset-index: ## DESTRUCTIVE: drop and recreate the search index
	@read -p "This wipes all ingested datasets. Type 'reset' to continue: " a && [ "$$a" = reset ]
	-$(KUBECTL) delete job init-index --ignore-not-found
	$(KUBECTL) apply -k jobs/init-index
	$(KUBECTL) wait --for=condition=complete job/init-index --timeout=5m && $(KUBECTL) logs job/init-index

logs: ## Tail logs of a component, e.g. make logs C=worker
	$(KUBECTL) logs -f -l component=$(C) --tail=100

# The whole catalog the site shows (search documents with their embeddings,
# profiles, semantic types, portals), as one .tar.gz, to load into a local
# Auctus with backend/catalog_snapshot.py (see the app's Contributing page).
# Read-only on the cluster. Written to FILE.part first, so a failed download
# never leaves a truncated FILE.
FILE ?= auctus-catalog.tar.gz
download-catalog: ## Download the catalog to load locally, e.g. make download-catalog [FILE=auctus-catalog.tar.gz]
	$(KUBECTL) exec -i deploy/worker -c worker -- python3 catalog_snapshot.py dump - > "$(FILE).part"
	mv "$(FILE).part" "$(FILE)"
	@echo "Saved to $(FILE). Load it locally: docker exec -i auctus-backend python3 catalog_snapshot.py load - < $(FILE)"

# ---------------------------------------------------------------------------
# Catalog versions
#
# A version is one OpenSearch index + one MinIO bucket of profiles (see
# backend/catalog_versions.py in the app repo). The site serves the version
# named in the auctus-v2-active-version ConfigMap (master if it doesn't exist).
# Uploading a version and switching the site are separate steps on purpose.
# Data is streamed as a .tar.gz through `kubectl exec` into the worker pod, which
# has the app code and embedding model, so only kubectl is needed locally.
# ---------------------------------------------------------------------------
WORKER_EXEC = $(KUBECTL) exec -i deploy/worker -c worker --
CV ?= python3 catalog_versions.py
ACTIVE_CM = auctus-v2-active-version
# COPYFILE_DISABLE keeps macOS tar from adding ._* metadata files.
TAR_CREATE = COPYFILE_DISABLE=1 tar czf -

define require_v
	@echo "$(V)" | grep -Eq '^[a-z0-9][a-z0-9-]*$$' || (echo "usage: $(1)" && exit 1)
endef

versions: ## List catalog versions and the one the site serves
	$(WORKER_EXEC) $(CV) list
	@printf '\nActive (served by the site): '; \
	  v=$$($(KUBECTL) get configmap $(ACTIVE_CM) -o jsonpath='{.data.CATALOG_VERSION}' 2>/dev/null); \
	  echo "$${v:-master}"

export: ## Download a version, e.g. make export V=master DIR=./catalog-master
	$(call require_v,make export V=<version> DIR=<folder>)
	@test -n "$(DIR)" || (echo "usage: make export V=<version> DIR=<folder>" && exit 1)
	mkdir -p "$(DIR)"
	$(WORKER_EXEC) $(CV) export $(V) - | tar xzf - -C "$(DIR)"
	@echo "Saved to $(DIR)"

publish: ## Upload a folder as a version, e.g. make publish V=profiler-v2 DIR=./out [REPLACE=1]
	$(call require_v,make publish V=<version> DIR=<folder> [REPLACE=1])
	@test -d "$(DIR)" || (echo "usage: make publish V=<version> DIR=<folder> [REPLACE=1]" && exit 1)
	$(TAR_CREATE) -C "$(DIR)" . | $(WORKER_EXEC) $(CV) publish $(V) - $(if $(REPLACE),--replace)
	@echo "Not live yet. To show it on the site: make use-version V=$(V)"

use-version: ## Point the site at a version, e.g. make use-version V=profiler-v2 (V=master to go back)
	$(call require_v,make use-version V=<version>)
	$(WORKER_EXEC) $(CV) exists $(V)
	set -- $$($(WORKER_EXEC) $(CV) names $(V)) && \
	  $(KUBECTL) create configmap $(ACTIVE_CM) --from-literal=CATALOG_VERSION=$(V) \
	    --from-literal=AUCTUS_INDEX_NAME=$$1 --from-literal=PROFILE_BUCKET_NAME=$$2 \
	    --dry-run=client -o yaml \
	  | $(KUBECTL) label --local -f - -o yaml app.kubernetes.io/part-of=auctus-v2 \
	  | $(KUBECTL) apply -f -
	$(KUBECTL) rollout restart deploy/backend
	$(KUBECTL) rollout status deploy/backend --timeout=5m
	@echo "The site now serves version '$(V)'."

delete-version: ## DESTRUCTIVE: delete a version's index and profiles, e.g. make delete-version V=profiler-v2
	$(call require_v,make delete-version V=<version>)
	@v=$$($(KUBECTL) get configmap $(ACTIVE_CM) -o jsonpath='{.data.CATALOG_VERSION}' 2>/dev/null); \
	  [ "$${v:-master}" != "$(V)" ] || (echo "'$(V)' is the version the site serves; switch first (make use-version V=master)" && exit 1)
	@read -p "This deletes version '$(V)' (search index and profiles). Type the version name to continue: " a && [ "$$a" = "$(V)" ]
	$(WORKER_EXEC) $(CV) delete $(V)
