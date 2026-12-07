# GKE Agent Substrate Workshop & Demo Platform

[![CI](https://github.com/devenes/gke-agent-substrate-workshop/actions/workflows/ci.yml/badge.svg)](https://github.com/devenes/gke-agent-substrate-workshop/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![Agent Substrate v1.0.1](https://img.shields.io/badge/Agent_Substrate-v1.0.1-0ea5e9.svg)](https://github.com/agent-substrate/substrate/releases/tag/v1.0.1)
[![GKE 1.37+](https://img.shields.io/badge/GKE_Standard-1.37%2B-4285F4.svg)](https://cloud.google.com/kubernetes-engine)
[![Go 1.27.4](https://img.shields.io/badge/Go-1.27.4-00ADD8.svg)](go.mod)
[![Terraform Google Provider v8](https://img.shields.io/badge/Terraform_Google-v8-7B42BC.svg)](terraform/versions.tf)

![GKE Agent Substrate Architecture Overview](docs/assets/cover-architecture.jpg)

A complete workshop repository, Terraform GKE 1.37+ reference infrastructure, demo applications, and 8 hands-on labs for **Agent Substrate v1.0.1 on Google Kubernetes Engine (GKE)**.

Agent Substrate is a CNCF Sandbox open-source, zero-trust runtime for running stateful sandboxed AI agents at high density on Kubernetes. It decouples logical agent sessions (**Actors**) from physical Kubernetes Pods (**Workers**), checkpoints idle actors to Google Cloud Storage, and restores memory and filesystem state onto warm sandboxes in under 500ms.

---

## Architecture Overview

This repository follows a strict **two-layer separation of concerns**:

1. **Layer 1: Cloud Infrastructure ([`terraform/`](terraform/))**
   - Uses `hashicorp/google` and `hashicorp/google-beta` (`~> 8.0`) only. Zero Kubernetes or Helm providers are mixed into Terraform state.
   - Provisions all required GCP APIs, a custom VPC with secondary Pod/Service ranges and Cloud NAT, private GKE Standard 1.37+ nodes (`enable_private_nodes = true`, `initial_node_count = 0`, Dataplane V2, `PodCertificateRequest` / `ClusterTrustBundle` APIs), a regional GCS snapshot bucket, a separate GCS sandbox assets bucket, an Artifact Registry Docker repository, least-privilege Workload Identity Federation IAM (with zero snapshot-bucket roles on `atelet`), and **4 isolated node pools**:
     - `ate-system-infra` (`e2-standard-4`, tainted): Control plane (`ate-api-server`, `ate-controller`, `atenet-router`, `atenet-egress`, `k8s-credential-provider`, `ate-idp-server`, `podcertcontroller`).
     - `ate-postgres` (`e2-standard-4`, tainted): Bundled PostgreSQL state store.
     - `ate-workers-gvisor` (`c3-standard-4`, uniform x86, `auto_upgrade=false`, no Spot, high-density `sysctls`): gVisor worker pools.
     - `ate-workers-microvm` (`c3-standard-4`, nested virtualization `/dev/kvm`, `auto_upgrade=false`, tainted `ate.dev/sandboxClass=microvm:NoSchedule`): Cloud Hypervisor microVM worker pool.

2. **Layer 2: Agent Substrate, Demo Apps & Workshop Labs ([`apps/`](apps/), [`manifests/`](manifests/), [`scripts/`](scripts/), [`Makefile`](Makefile))**
   - Installs Agent Substrate `v1.0.1` pre-built images (`ghcr.io/agent-substrate/substrate`) onto the GKE cluster via [`scripts/install-substrate.sh`](scripts/install-substrate.sh).
   - Ships three tested, zero-dependency Go applications:
     - [`apps/stateful-agent/`](apps/stateful-agent/): Tracks 3 state layers (RAM, rootfs, `durableDir`), reads live `systemInfo.actorMetadata`, tests outbound HTTPS through `atenet-egress`, and audits zero secrets in the sandbox.
     - [`apps/tool-runner/`](apps/tool-runner/): Second OCI binary sharing a warm `WorkerPool` across tenants (Lab 4).
     - [`apps/router-client/`](apps/router-client/): In-cluster SPIFFE mTLS client (`PodCertificate` + `ClusterTrustBundle`) for multiplexing and request-parking load tests (Labs 3 and 5).

```mermaid
flowchart TB
    Client["Client Pod or kubectl ate proxy\n(SPIFFE PodCertificate + header: ate-target-actor)"]

    subgraph ControlPlane["Substrate Control Plane (ate-system-infra Node Pool)"]
        Router["atenet-router\n(Envoy + ext_proc + Request Parking)"]
        API["ate-api-server\n(gRPC Control API + OpenFGA AuthZ)"]
        Controller["ate-controller\n(Reconciles WorkerPool & SandboxConfig CRDs)"]
        Egress["atenet-egress\n(MITM TLS + EgressPolicy + Header Injection)"]
        CredProv["k8s-credential-provider\n(Atespace-to-Namespace Secret Policy)"]
    end

    subgraph Database["State Store (ate-postgres Node Pool)"]
        PG[("PostgreSQL")]
    end

    subgraph WorkerNode["GKE Worker Nodes (ate-workers-gvisor / ate-workers-microvm)"]
        Atelet["atelet DaemonSet\n(OCI Bundles, Snapshot Streaming, Asset Cache)"]
        Worker["Worker Pods\n(ateworker-gvisor or ateworker-microvm + atunnel)"]
    end

    subgraph Storage["Google Cloud Storage"]
        SnapBucket[("Snapshot Bucket\n(Per-Actor Downscoped Tokens)")]
        AssetBucket[("Assets Bucket\n(atelet read-only)")]
    end

    Client -->|"mTLS :443 / CONNECT :8444"| Router
    Router -->|"ResumeActor"| API
    API --> PG
    Controller --> API
    API -->|"Run / Restore / Suspend"| Atelet
    Atelet --> Worker
    Atelet --> SnapBucket
    Atelet --> AssetBucket
    Router -->|"mTLS :443"| Worker
    Worker -->|"mTLS CONNECT (Actor Cert)"| Egress
    Egress --> CredProv
    Egress --> API
```

---

## 8 Hands-On Workshop Labs

See [`docs/04-labs-step-by-step-guide.md`](docs/04-labs-step-by-step-guide.md) for full walkthroughs, diagrams, and expected outputs.

| Target | Lab Scenario | Script / Manifests | Capability Demonstrated |
| :--- | :--- | :--- | :--- |
| `make lab1` | **1. Full-State Persistence & Teleport** | [`lab1-state-teleport.sh`](scripts/lab1-state-teleport.sh) | Preserves RAM, rootfs, and `durableDir` counters across `--mode=sync` suspend and on-demand wakeup while reading live `actorMetadata`. |
| `make lab2` | **2. Snapshot Fidelity Modes** | [`lab2-snapshot-fidelities.sh`](scripts/lab2-snapshot-fidelities.sh) | Compares `MEMORY` (`3/3/3`), `ROOTFS` (`1/3/3`), and `VOLUMES` (`1/1/3`) checkpoints side by side on the same image. |
| `make lab3` | **3. High-Density Multiplexing** | [`lab3-density-multiplex.sh`](scripts/lab3-density-multiplex.sh) | Multiplexes 12 stateful actors across 2 warm worker Pods in two waves over SPIFFE mTLS, verifying RAM persistence and zero Pod churn. |
| `make lab4` | **4. Multi-Template Shared Pool** | [`lab4-multi-template.sh`](scripts/lab4-multi-template.sh) | Runs `stateful-agent` (`tenant-alpha`) and `tool-runner` (`tenant-beta`) on one shared `WorkerPool` via `workerSelector`. |
| `make lab5` | **5. Request Parking Under Saturation** | [`lab5-request-parking.sh`](scripts/lab5-request-parking.sh) | Saturates a 2-slot `WorkerPool` with 4 actors and shows `atenet-router` parking requests until slots free up instead of returning 503. |
| `make lab6` | **6. Zero-Trust Egress & Credential Injection** | [`lab6-zero-trust-egress.sh`](scripts/lab6-zero-trust-egress.sh) | Proves zero secrets inside sandbox, default-deny egress, MITM `trustBundle`, Kubernetes Secret injection, and per-actor `actorJwt` minting. |
| `make lab7` | **7. OpenFGA AuthZ, Tags & Upgrades** | [`lab7-authz-tags-upgrade.sh`](scripts/lab7-authz-tags-upgrade.sh) | Enforces per-atespace `AccessPolicy`, forks a new actor from a published snapshot `Tag`, and upgrades a suspended actor from v1 to v2. |
| `make lab8` | **8. gVisor vs Cloud Hypervisor microVM** | [`lab8-gvisor-vs-microvm.sh`](scripts/lab8-gvisor-vs-microvm.sh) | Runs the same image on `gvisor` and `microvm` (`/dev/kvm`), comparing `/proc/version` and verifying guest RAM + `virtio-fs` snapshots. |

---

## Training Curriculum & Documentation

Start from the [Documentation Hub](docs/README.md) for role-based learning paths, or jump directly to any guide:

| Document | Focus Area |
| :--- | :--- |
| [`docs/00-foundations-and-prerequisites.md`](docs/00-foundations-and-prerequisites.md) | Primer on containers vs gVisor vs microVMs, SPIFFE mTLS (`PodCertificate` + `ClusterTrustBundle`), Workload Identity Federation, OCI digests, two-layer IaC, and glossary. |
| [`docs/01-concepts-and-architecture.md`](docs/01-concepts-and-architecture.md) | Why Pods hit limits for agents, Actor vs Worker model, split APIs (CRDs vs PostgreSQL gRPC), Golden Snapshots, 7 Actor states, zero-trust model. |
| [`docs/02-component-analysis.md`](docs/02-component-analysis.md) | Engineering breakdown of every component (`ate-api-server`, `ate-controller`, `atelet`, `ateworker-gvisor`, `ateworker-microvm`, `atenet-router`, `atenet-egress`, `k8s-credential-provider`, `ate-idp-server`, `podcertificate-controller`) and failure impact analysis. |
| [`docs/03-infrastructure-and-capacity-math.md`](docs/03-infrastructure-and-capacity-math.md) | Terraform design, GKE 1.37+ requirements, node pool isolation, threat-model IAM bindings, oversubscription capacity math, and estimated hourly GCP cost. |
| [`docs/04-labs-step-by-step-guide.md`](docs/04-labs-step-by-step-guide.md) | Complete step-by-step instructions, commands, diagrams, and expected outputs for Labs 1 to 8. |
| [`docs/05-production-gotchas-and-troubleshooting.md`](docs/05-production-gotchas-and-troubleshooting.md) | Real-world GKE operational traps (`CRASHED` actors, SPIFFE allowlists, `k8s-credential-provider` restarts, egress cache TTLs, `SSD_TOTAL_GB` quota, `/dev/kvm` taints, observability checks). |
| [`docs/06-instructor-workshop-guide.md`](docs/06-instructor-workshop-guide.md) | 3-hour workshop agenda, presenter checklist, two-terminal live demo setup, talking points, and Q&A bank. |
| [`docs/07-advanced-production-patterns.md`](docs/07-advanced-production-patterns.md) | Cloud SQL HA, zero-downtime worker pool rolling upgrades, wiring real AI agents (ADK, LangGraph, MCP) to Gemini / Vertex AI with zero secrets, security hardening checklist, SLOs, and cost engineering. |
| [`docs/diagrams/`](docs/diagrams/) | Standalone `.mmd` Mermaid diagram source files for workshop slides and architecture reviews. |

---

## Quickstart Workflow

### Prerequisites

- Google Cloud project with billing enabled and `gcloud` authenticated (`gcloud auth application-default login`)
- Terraform `>= 1.10.0` (tested on `1.17.x`)
- Go `>= 1.27.4` (matches upstream Agent Substrate `v1.0.1`)
- Docker (with Buildx for `linux/amd64` builds), `kubectl`, `jq`, `curl`, `python3`
- `kubectl-ate` plugin (`v1.0.1`, install verified release binary with `make install-tools` via [`scripts/install-kubectl-ate.sh`](scripts/install-kubectl-ate.sh))

### Provision, Install, and Run

```bash
# 1. Configure and provision Layer 1 infrastructure (GKE 1.37+, VPC, GCS, IAM, AR)
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# Edit terraform/terraform.tfvars with your project_id
make infra-init
make infra-plan
make infra-up
make kubeconfig

# 2. Install Agent Substrate v1.0.1 control plane (Layer 2)
make substrate-install

# 3. Build demo images and render digest-pinned ActorTemplates
make build-images
make render-templates

# 4. Apply base Kubernetes resources and WorkerPools
make base-apply
make workerpools-apply

# 5. Verify environment readiness and run labs
make preflight
make lab1
# Or run all 8 labs sequentially end to end
make verify-labs
```

### Teardown

```bash
make labs-clean
make substrate-uninstall
make infra-down
```

---

## Local Validation (No GCP Deploy Needed)

Run all static checks, Terraform validation, Go unit tests, YAML lint, ShellCheck, and documentation style checks locally:

```bash
make test
make lint
```

---

## Repository Structure

```text
.
├── .github/
│   ├── ISSUE_TEMPLATE/           # Structured bug report and feature request forms
│   ├── PULL_REQUEST_TEMPLATE.md  # Contributor PR checklist
│   ├── dependabot.yml            # Automated updates for Go, Docker, Terraform, and GitHub Actions
│   └── workflows/ci.yml          # Terraform, Go, Docker build, YAML, Kustomize, ShellCheck, and link CI
├── CODE_OF_CONDUCT.md            # Community conduct standards
├── CONTRIBUTING.md               # Development workflow, local checks, and contribution guidelines
├── LICENSE                       # Apache License 2.0
├── Makefile                      # Unified workflow targets for tools, infra, install, and Labs 1 to 8
├── SECURITY.md                   # Security model notes and private vulnerability reporting
├── apps/
│   ├── stateful-agent/           # 3-layer stateful HTTP agent + egress tester + unit tests + Dockerfile
│   ├── tool-runner/              # Second actor binary for Lab 4 multi-template pool + tests + Dockerfile
│   └── router-client/            # Hardened non-root SPIFFE mTLS driver for Labs 3 and 5 + tests + Dockerfile
├── docs/
│   ├── README.md                 # Documentation Hub and role-based learning paths
│   ├── 00-foundations-and-prerequisites.md
│   ├── 01-concepts-and-architecture.md
│   ├── 02-component-analysis.md
│   ├── 03-infrastructure-and-capacity-math.md
│   ├── 04-labs-step-by-step-guide.md
│   ├── 05-production-gotchas-and-troubleshooting.md
│   ├── 06-instructor-workshop-guide.md
│   ├── 07-advanced-production-patterns.md
│   ├── assets/                   # README cover illustration
│   └── diagrams/                 # Standalone Mermaid diagram (.mmd) files
├── manifests/
│   ├── k8s/
│   │   ├── base/                 # Namespaces, demo Secret, identity SAs, router-client SA + Deployment template
│   │   ├── policies/             # k8s-credential-provider namespace policy ConfigMap
│   │   └── workerpools/          # ate.dev/v1 WorkerPool CRDs (gvisor, shared, parking, microvm)
│   └── substrate/
│       ├── templates/            # Protojson ActorTemplate definitions (rendered with @sha256 digests)
│       └── policies/             # EgressPolicy and OpenFGA AccessPolicy manifests
├── scripts/                      # Verified kubectl-ate installer, Layer 2 installer, image builder, preflight, Labs 1 to 8
└── terraform/                    # Layer 1 GCP/GKE 1.37+ infrastructure (hashicorp/google ~> 8.0 only) + backend.tf.example
```

## Contributing & Security

- Contributions are welcome! See [`CONTRIBUTING.md`](CONTRIBUTING.md) and [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).
- To report a security issue, see [`SECURITY.md`](SECURITY.md).

## License

Apache License 2.0. See [`LICENSE`](LICENSE).