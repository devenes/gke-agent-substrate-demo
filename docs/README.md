# Documentation Hub

Welcome to the **GKE Agent Substrate Workshop & Demo Platform** documentation. Every guide in this directory is grounded in **Agent Substrate v1.0.1** on **GKE Standard 1.37+** and verified against live GCP deployments.

## Choose Your Learning Path

| Persona | Recommended Reading Order |
| :--- | :--- |
| **New to Sandboxes, SPIFFE, or Agent Substrate** | [`00`](00-foundations-and-prerequisites.md) -> [`01`](01-concepts-and-architecture.md) -> [`04`](04-labs-step-by-step-guide.md) (Labs 1 to 4) |
| **Platform / GKE Infrastructure Engineer** | [`01`](01-concepts-and-architecture.md) -> [`02`](02-component-analysis.md) -> [`03`](03-infrastructure-and-capacity-math.md) -> [`05`](05-production-gotchas-and-troubleshooting.md) -> [`07`](07-advanced-production-patterns.md) |
| **Security & Zero-Trust Architect** | [`00`](00-foundations-and-prerequisites.md) -> [`02`](02-component-analysis.md) -> [`04`](04-labs-step-by-step-guide.md) (Labs 6, 7, 8) -> [`07`](07-advanced-production-patterns.md) |
| **Workshop Instructor / Demo Presenter** | [`06`](06-instructor-workshop-guide.md) -> [`04`](04-labs-step-by-step-guide.md) -> [`05`](05-production-gotchas-and-troubleshooting.md) |

---

## Complete Guide Index

| # | Document | Level | Focus Area |
| :-: | :--- | :---: | :--- |
| 00 | [`00-foundations-and-prerequisites.md`](00-foundations-and-prerequisites.md) | Foundations | Containers vs gVisor vs microVMs, SPIFFE mTLS (`PodCertificate` + `ClusterTrustBundle`), Workload Identity Federation, OCI digests, two-layer IaC, and A-to-Z glossary. |
| 01 | [`01-concepts-and-architecture.md`](01-concepts-and-architecture.md) | Core | Why Pods hit limits for AI agents, Actor vs Worker decoupling, split APIs (CRDs vs PostgreSQL gRPC), Golden Snapshots, 7 Actor states, snapshot fidelities, and zero-trust model. |
| 02 | [`02-component-analysis.md`](02-component-analysis.md) | Core | Component-by-component breakdown (`ate-api-server`, `ate-controller`, `atelet`, `ateworker-gvisor`, `ateworker-microvm`, `atenet-router`, `atenet-egress`, `k8s-credential-provider`, `ate-idp-server`, `podcertificate-controller`) and failure impact matrix. |
| 03 | [`03-infrastructure-and-capacity-math.md`](03-infrastructure-and-capacity-math.md) | Core | Terraform Layer 1 design (`hashicorp/google ~> 8.0`), GKE 1.37+ rules, 4 isolated node pools, least-privilege IAM, oversubscription math, and hourly GCP cost breakdown. |
| 04 | [`04-labs-step-by-step-guide.md`](04-labs-step-by-step-guide.md) | Hands-On | Complete step-by-step walkthroughs, commands, and expected outputs for Labs 1 to 8. |
| 05 | [`05-production-gotchas-and-troubleshooting.md`](05-production-gotchas-and-troubleshooting.md) | Operations | Real-world GKE operational runbook: `CRASHED` actors, SPIFFE allowlists, `k8s-credential-provider` restart rules, egress cache TTLs, `SSD_TOTAL_GB` quota, `/dev/kvm` taints, and observability checks. |
| 06 | [`06-instructor-workshop-guide.md`](06-instructor-workshop-guide.md) | Delivery | 3-hour workshop agenda, 30-minute pre-session checklist, two-terminal live demo layout, talking points, and Q&A bank. |
| 07 | [`07-advanced-production-patterns.md`](07-advanced-production-patterns.md) | Advanced | Cloud SQL HA, zero-downtime worker node upgrades, real AI agent / LLM egress patterns (Gemini, Vertex AI, MCP, Secret Manager, OIDC federation), security hardening checklist, SLOs, and cost engineering. |

---

## Architecture Diagrams Source

Standalone Mermaid `.mmd` files in [`diagrams/`](diagrams/) for architecture reviews and slide decks:

- [`01-overall-architecture.mmd`](diagrams/01-overall-architecture.mmd) - End-to-end control plane, worker node, and GCS storage topology
- [`02-actor-lifecycle-state-machine.mmd`](diagrams/02-actor-lifecycle-state-machine.mmd) - All 7 Actor lifecycle states and transitions
- [`03-request-wakeup-sequence.mmd`](diagrams/03-request-wakeup-sequence.mmd) - On-demand SPIFFE mTLS request wakeup sequence
- [`04-zero-trust-egress-and-credential-injection.mmd`](diagrams/04-zero-trust-egress-and-credential-injection.mmd) - Transparent egress redirect, MITM TLS, Secret injection, and `actorJwt`
- [`05-gke-node-pool-topology.mmd`](diagrams/05-gke-node-pool-topology.mmd) - Four-pool GKE Standard 1.37+ isolation layout
- [`06-request-parking-flow.mmd`](diagrams/06-request-parking-flow.mmd) - `atenet-router` request parking state machine under saturation
