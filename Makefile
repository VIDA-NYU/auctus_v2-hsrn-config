# Auctus v2 on HSRN.
#
# Every target runs in namespace $(NS), regardless of kubectl's current context
# namespace. NS must match the `namespace:` in k8s/ and jobs/*/kustomization.yaml.
NS ?= auctus-v2
KUBECTL = kubectl -n $(NS)

.PHONY: help check secrets deploy status set-tag ingest reset-index logs

help:
	@grep -E '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | awk -F':.*?## ' '{printf "  %-12s %s\n", $$1, $$2}'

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

LIMIT ?= 10
ingest: ## Run ingestion, e.g. make ingest LIMIT=1 (max datasets per domain)
	-$(KUBECTL) delete job ingest --ignore-not-found
	kubectl kustomize jobs/ingest | sed -E 's/^( +value: )"10"$$/\1"$(LIMIT)"/' | $(KUBECTL) apply -f -
	$(KUBECTL) wait --for=condition=complete job/ingest --timeout=30m && $(KUBECTL) logs job/ingest --tail=20

reset-index: ## DESTRUCTIVE: drop and recreate the search index
	@read -p "This wipes all ingested datasets. Type 'reset' to continue: " a && [ "$$a" = reset ]
	-$(KUBECTL) delete job init-index --ignore-not-found
	$(KUBECTL) apply -k jobs/init-index
	$(KUBECTL) wait --for=condition=complete job/init-index --timeout=5m && $(KUBECTL) logs job/init-index

logs: ## Tail logs of a component, e.g. make logs C=worker
	$(KUBECTL) logs -f -l component=$(C) --tail=100
