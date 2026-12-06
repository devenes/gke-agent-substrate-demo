.DEFAULT_GOAL := help

SUBSTRATE_VERSION ?= v1.0.1
IMAGE_TAG ?= v1.0.0
SANDBOX_CLASSES ?= gvisor,microvm

.PHONY: help infra-init infra-plan infra-up infra-down kubeconfig \
	substrate-install substrate-uninstall build-images render-templates \
	base-apply workerpools-apply preflight status \
	lab1 lab2 lab3 lab4 lab5 lab6 lab7 lab8 labs-clean \
	test lint

help: ## Show available workshop targets
	@awk 'BEGIN {FS = ":.*##"; printf "\nGKE Agent Substrate Workshop Targets:\n\n"} \
		/^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2 } \
		END { printf "\n" }' $(MAKEFILE_LIST)

infra-init: ## Initialize Terraform providers in terraform/
	terraform -chdir=terraform init

infra-plan: ## Preview GCP infrastructure changes via Terraform
	terraform -chdir=terraform plan

infra-up: ## Provision VPC, IAM, GCS buckets, Artifact Registry, and GKE 1.37+ cluster
	terraform -chdir=terraform apply

infra-down: ## Destroy Terraform-managed GCP infrastructure
	terraform -chdir=terraform destroy

kubeconfig: ## Configure kubectl credentials from Terraform outputs
	@eval "$$(terraform -chdir=terraform output -raw kubeconfig_command)"

substrate-install: ## Install Agent Substrate control plane (v1.0.1) via ate-setup
	SUBSTRATE_VERSION=$(SUBSTRATE_VERSION) SANDBOX_CLASSES=$(SANDBOX_CLASSES) \
		./scripts/install-substrate.sh install

substrate-uninstall: ## Remove Agent Substrate control plane while keeping GKE cluster
	SUBSTRATE_VERSION=$(SUBSTRATE_VERSION) ./scripts/install-substrate.sh uninstall

build-images: ## Build and push workshop demo images to Artifact Registry
	IMAGE_TAG=$(IMAGE_TAG) ./scripts/build-and-push.sh

render-templates: ## Render ActorTemplate YAML files with sha256 image digests
	./scripts/render-templates.sh

base-apply: ## Apply workshop namespaces, demo secrets, identities, and router-client pod
	kubectl apply -k manifests/k8s/base
	@if [ -f manifests/substrate/rendered/router-client-deployment.yaml ]; then \
		kubectl apply -f manifests/substrate/rendered/router-client-deployment.yaml; \
	fi

workerpools-apply: ## Apply all four WorkerPool CRD manifests
	kubectl apply -f manifests/k8s/workerpools/

preflight: ## Run pre-flight workshop readiness checks
	./scripts/preflight-check.sh

status: ## Show GKE nodes, Substrate control plane pods, WorkerPools, Workers, and Actors
	@echo "=== 1. GKE Nodes & Workload Labels ==="
	kubectl get nodes -L ate.dev/workloadType,ate.dev/pool-role,ate.dev/vm-family
	@echo ""
	@echo "=== 2. Agent Substrate Control Plane (ate-system) ==="
	kubectl -n ate-system get pods
	@echo ""
	@echo "=== 3. WorkerPools & SandboxConfigs ==="
	kubectl get workerpools -A
	kubectl get sandboxconfigs
	@echo ""
	@echo "=== 4. Registered Workers & Actors ==="
	kubectl ate get workers || true
	kubectl ate get actors -A || true

lab1: ## Run Lab 1: Full-state persistence and sub-second actor teleport
	./scripts/lab1-state-teleport.sh

lab2: ## Run Lab 2: Snapshot fidelity comparison (MEMORY vs ROOTFS vs VOLUMES)
	./scripts/lab2-snapshot-fidelities.sh

lab3: ## Run Lab 3: High-density multiplexing (12 actors on 2 worker pods)
	./scripts/lab3-density-multiplex.sh

lab4: ## Run Lab 4: Multi-template shared WorkerPool across two tenant atespaces
	./scripts/lab4-multi-template.sh

lab5: ## Run Lab 5: Request parking under WorkerPool saturation
	./scripts/lab5-request-parking.sh

lab6: ## Run Lab 6: Zero-trust egress, Secret injection, and actorJwt minting
	./scripts/lab6-zero-trust-egress.sh

lab7: ## Run Lab 7: OpenFGA AccessPolicy, Snapshot Tags, and v2 template upgrade
	./scripts/lab7-authz-tags-upgrade.sh

lab8: ## Run Lab 8: Sandbox class comparison (gVisor vs Cloud Hypervisor microVM)
	./scripts/lab8-gvisor-vs-microvm.sh

labs-clean: ## Delete workshop actors, tags, policies, templates, and WorkerPools
	@for actor in $$(kubectl ate get actors -a tenant-alpha --no-headers 2>/dev/null | awk '{print $$2}'); do \
		kubectl ate delete actor "$$actor" -a tenant-alpha || true; \
	done
	@for actor in $$(kubectl ate get actors -a tenant-beta --no-headers 2>/dev/null | awk '{print $$2}'); do \
		kubectl ate delete actor "$$actor" -a tenant-beta || true; \
	done
	@kubectl ate delete tag lab7-golden-v1 -a tenant-alpha >/dev/null 2>&1 || true
	@kubectl ate delete access-policy -a tenant-alpha >/dev/null 2>&1 || true
	@kubectl ate delete access-policy -a tenant-beta >/dev/null 2>&1 || true
	@kubectl delete -f manifests/k8s/workerpools/ --ignore-not-found=true

test: ## Run Go unit tests with race detector
	go test -v -race ./...
	go vet ./...

lint: ## Run Terraform fmt/validate, yamllint, shellcheck, and docs style checks
	terraform -chdir=terraform fmt -check -diff
	terraform -chdir=terraform init -backend=false >/dev/null
	terraform -chdir=terraform validate
	yamllint -c .yamllint.yaml manifests/ .github/workflows/ci.yml .yamllint.yaml
	bash -n scripts/*.sh
	shellcheck --severity=warning -x scripts/*.sh
	python3 scripts/check-docs-style.py
