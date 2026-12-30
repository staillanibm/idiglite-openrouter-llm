# llm-openrouter: make precheck, make deploy, then make postcheck. Cluster values come from project.env.

SHELL       := /bin/bash
.SHELLFLAGS := -eo pipefail -c
.ONESHELL:
.SILENT:
.DEFAULT_GOAL := help

# Every value of project.env is a make variable, also exported to the commands
-include project.env
export

VARS := LLM_NAMESPACE LLM_HOSTNAME GATEWAY_NAME GATEWAY_NAMESPACE IDIG_NAMESPACE REGISTRY_URL IDIG_VERSION IMAGE_PULL_POLICY NODE_ARCH \
	MIN_REPLICAS MAX_REPLICAS COST_LIMIT_USD_PER_DAY COST_LIMIT_USD_PER_PROJECT_PER_DAY PII_ADAPTER_URL GUARDRAIL_ADAPTER_URL \
	OTLP_ENDPOINT TLS_ISSUER_KIND TLS_ISSUER_NAME SECRETS_MODE \
	$(if $(filter vault,$(SECRETS_MODE)),VAULT_STORE_NAME VAULT_LLM_PATH)
RENDER := kubectl kustomize k8s | flux envsubst --strict
APPLY  := kubectl apply --server-side --force-conflicts
RENDER_VAULT_SECRETS := kubectl kustomize secrets/vault | flux envsubst --strict
# Contains the secrets: never print it
RENDER_LOCAL_SECRETS := jq -Rn -f secrets/env.jq secrets.env | jq -f secrets/local.jq

help: ## Show this help
	grep -E '^[a-z-]+:.*## ' Makefile | awk -F':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'

# Fails before anything is changed if a value is missing
env:
	test -f project.env || { echo "project.env is missing: cp project.env.example project.env"; exit 1; }
	for v in $(VARS); do [ -n "$${!v}" ] || { echo "$$v is not set in project.env"; exit 1; }; done

# The commands on a client need its name
name: env
	[ -n "$$NAME" ] || { echo "Give the name of the client: NAME=team-a"; exit 1; }

precheck: env ## Check that everything is ready for make deploy
	./precheck.sh

deploy: precheck ## Deploy the proxy, its secrets and its autoscaler
	$(APPLY) -f <(flux envsubst --strict < k8s/namespace.yaml)
	./secrets.sh
	./apply.sh

secrets: env ## Write the secrets to the cluster or to Vault, according to SECRETS_MODE
	./secrets.sh

client: name ## Give access to the client NAME: prints its secret, once. If it exists, replaces its secret
	./client.sh add "$$NAME"

client-delete: name ## Remove the access of the client NAME
	./client.sh delete "$$NAME"

client-list: env ## List the clients
	./client.sh list

postcheck: env ## Check the gateway, the access rules, every model and the policies. Costs less than a cent
	./postcheck.sh

build: env ## Print the manifests rendered with this cluster's values, without the secrets
	$(RENDER)
	[ "$$SECRETS_MODE" != vault ] || { echo ---; $(RENDER_VAULT_SECRETS); }

destroy: env ## Delete the proxy, its clients and its namespace (CONFIRM=yes)
	[ "$(CONFIRM)" = yes ] || { echo "Deletes the proxy and the access of every client: make destroy CONFIRM=yes"; exit 1; }
	$(RENDER) | kubectl delete --ignore-not-found -f -

.PHONY: help env name precheck deploy secrets client client-delete client-list postcheck build destroy
