# 00. Foundations and Prerequisites

If you are new to sandboxed Kubernetes runtimes, SPIFFE mTLS, Workload Identity Federation, or Agent Substrate, read this primer first. It explains every core technology in this repository from first principles before you run Lab 1.

## 1. Why Untrusted AI Agents Need Sandboxes (Containers vs gVisor vs microVMs)

A standard Linux container is not a hard security boundary. All containers on a Linux node share the same host kernel through Linux namespaces and cgroups. If prompt-injected or AI-generated code exploits a Linux kernel syscall vulnerability inside a regular container, it can escape onto the host node and access sibling workloads.

Agent Substrate refuses to run plain Linux containers. Every agent session (**Actor**) runs inside one of two hardware-backed or kernel-isolated **sandbox classes**:

| Isolation Model | How It Works | Kernel Shared With Host? | Resume Speed / Overhead | Best Fit |
| :--- | :--- | :---: | :--- | :--- |
| **Standard Linux container** (rejected by Substrate) | Namespaces + cgroups on host kernel | Yes | Fast / lowest | Trusted internal microservices only |
| **gVisor (`runsc`)** | Userspace application kernel written in Go intercepts Linux syscalls before they touch the host | No (userspace Sentry) | Sub-second (~130 to 300ms warm restore) / low overhead | High-density coding agents, HTTP/MCP tool runners, Python/Node/Go runtimes |
| **Cloud Hypervisor microVM** | Dedicated lightweight virtual machine via hardware virtualization (`/dev/kvm`) with its own Linux guest kernel and `virtio-fs` | No (separate guest Linux kernel) | Sub-second to ~1s warm restore / higher per-VM memory overhead (min 128 MiB guest RAM) | Workloads needing full Linux kernel compatibility, strict hardware-enforced tenant boundaries, or per-container cgroup limits |

```mermaid
flowchart LR
    subgraph Plain["Plain Container (Not Allowed)"]
        App0["Agent Process"] --> HostK0["Shared Host Linux Kernel"]
    end

    subgraph GVisor["gVisor Sandbox (ateworker-gvisor)"]
        App1["Agent Process"] --> Sentry["gVisor Sentry\n(Userspace Kernel)"]
        Sentry -->|"Minimal filtered syscalls"| HostK1["Host Linux Kernel"]
    end

    subgraph MicroVM["Cloud Hypervisor microVM (ateworker-microvm)"]
        App2["Agent Process"] --> GuestK["Dedicated Guest Linux Kernel\n(e.g. Linux 6.18.x)"]
        GuestK --> KVM["KVM Hardware Virtualization (/dev/kvm)"]
        KVM --> HostK2["Host Linux Kernel"]
    end
```

In Lab 8, you run the exact same `stateful-agent` container image on both sandbox classes and inspect `/proc/version`: gVisor reports its Sentry ABI (`Linux version 4.19.0-gvisor`), while microVM reports a dedicated Linux guest kernel (`Linux version 6.18.56`).

## 2. How SPIFFE mTLS Works on GKE 1.37+ (`PodCertificate` and `ClusterTrustBundle`)

Traditional Kubernetes clusters often rely on bearer tokens, static TLS secrets, or heavy service mesh sidecars to authenticate pod-to-pod traffic. Kubernetes 1.37 introduces native beta APIs that Agent Substrate uses directly:

1. **`PodCertificateRequest` (`certificates.k8s.io/v1beta1`):** Kubelet requests a short-lived X.509 certificate for a pod directly from an in-cluster signer (`podcertificate-controller`) and projects the combined private key + certificate chain into the pod as a read-only file (for example `/run/router-client/credential-bundle.pem`). Kubelet rotates it automatically before expiry with zero pod restarts.
2. **SPIFFE Identity URI:** Each certificate embeds a cryptographic identity in its Subject Alternative Name (SAN), such as:
   `spiffe://cluster.local/ns/ate-workshop-client/sa/router-client`
3. **`ClusterTrustBundle` (`certificates.k8s.io/v1beta1`):** Distributes the trusted CA certificates (`router-ca.pem`) to every pod via a projected volume without copying Secrets across namespaces.

When [`apps/router-client/`](../apps/router-client/) connects to `atenet-router.ate-system.svc:443`, both sides verify each other's certificates (mutual TLS). `atenet-router` accepts the connection only if the client's SPIFFE ID appears in `--ingress-allowed-spiffe-ids`.

## 3. Workload Identity Federation (WIF) and Downscoped GCS Tokens

On Google Cloud, never create or download long-lived JSON service account key files. Instead, this repository uses **GKE Workload Identity Federation (`<project_id>.svc.id.goog`)**:

- A Kubernetes ServiceAccount (such as `ns/ate-system/sa/ate-api-server`) is bound directly in GCP IAM using a federated principal URI.
- To protect multi-tenant snapshots on worker nodes (Threat Model T-08 and T-36), `atelet` receives **zero IAM roles** on the snapshot bucket.
- On every actor suspend or restore, `ate-api-server` impersonates `ate-snapshot-transfer` (using `roles/iam.serviceAccountTokenCreator`) and mints a short-lived Credential Access Boundary (downscoped) token restricted strictly to that single actor's GCS object prefix. Even if an attacker compromised a worker node, they could not read or modify another actor's snapshots.

## 4. Immutable OCI Image Digests (`@sha256:`)

Container tags like `:latest` or `:v1.0.0` are mutable pointers. If you checkpoint an actor's RAM and filesystem state, then later overwrite `:v1.0.0` with a new binary, restoring that snapshot against mismatched rootfs layers would corrupt the sandbox.

Agent Substrate prevents this at admission time: every `ActorTemplate` must specify a content-addressed SHA-256 digest (`<registry>/<repo>/<image>@sha256:...`). In this workshop:
- [`scripts/build-and-push.sh`](../scripts/build-and-push.sh) uses Docker Buildx with native Go cross-compilation (`FROM --platform=$BUILDPLATFORM`) and `--metadata-file` to record exact pushed digests in `.env.images`.
- [`scripts/render-templates.sh`](../scripts/render-templates.sh) validates `@sha256:` presence and renders ready-to-apply manifests into `manifests/substrate/rendered/`.

## 5. Why This Repo Uses Strict Two-Layer IaC

Combining GCP infrastructure (`google_container_cluster`) and in-cluster Kubernetes/Helm resources in the same Terraform state causes frequent plan failures when clusters are recreated, upgraded, or destroyed.

This platform separates responsibilities cleanly:
- **Layer 1 ([`terraform/`](../terraform/)):** Only `hashicorp/google` and `hashicorp/google-beta` (`~> 8.0`). Manages APIs, VPC, Cloud NAT, GCS buckets, Artifact Registry, IAM, GKE 1.37+, and node pools.
- **Layer 2 ([`scripts/`](../scripts/), [`manifests/`](../manifests/), [`Makefile`](../Makefile)):** Reads Layer 1 outputs (`terraform output -json`) and deploys Agent Substrate `v1.0.1`, workshop namespaces, `WorkerPool` CRDs, and lab workloads via `ate-setup`, `kubectl`, and `kubectl ate`.

## 6. Workshop Glossary

| Term | Plain-English Definition |
| :--- | :--- |
| **Actor** | One stateful, sandboxed AI agent session addressed by `(atespace, name)`. Decoupled from Kubernetes Pods; suspends to GCS when idle and wakes in under 500ms. |
| **ActorTemplate** | Immutable blueprint defining an actor's digest-pinned container image(s), resource limits, `durableDir` volumes, `systemInfo` projections, `wakeupProbe`, `snapshotConfig`, and `workerSelector`. |
| **Atespace** | Logical tenant isolation boundary inside Agent Substrate (stored in PostgreSQL, separate from Kubernetes namespaces). |
| **AccessPolicy** | OpenFGA role binding (`owner`, `editor`, `viewer`) controlling who can manage resources globally or inside a specific `Atespace`. |
| **durableDir** | Persistent directory volume attached to an actor whose files survive across every snapshot fidelity mode (`MEMORY`, `ROOTFS`, `VOLUMES`) and across template upgrades. |
| **EgressPolicy** | Per-actor outbound allowlist and credential injection rules enforced by `atenet-egress`. Default behavior with no policy is deny-all. |
| **Golden Snapshot** | Pre-warmed checkpoint captured once when an `ActorTemplate` is created (after `wakeupProbe` returns HTTP 200), allowing new actors to start warm instead of cold-booting. |
| **Request Parking** | `atenet-router` feature that briefly holds inbound requests in a bounded queue (`--parked-request-budget`, default 5s) when a `WorkerPool` is momentarily saturated, serving them as soon as a slot frees up. |
| **SandboxConfig** | Cluster-scoped CRD (`ate.dev/v1`) pinning sandbox runtime binary URLs and SHA-256 checksums for `gvisor` or `microvm`. |
| **systemInfo** | Special read-only volume projected dynamically by `atelet` on every actor resume to inject live `actorMetadata` (`actor-name`, `atespace`, `actor-uid`) and `trustBundle` CA certificates. |
| **Tag** | Named, durable copy of a suspended actor's snapshot (private to an `Atespace` or `published` across atespaces) used to fork new actors from a checkpoint. |
| **WorkerPool** | Kubernetes CRD (`ate.dev/v1`) reconciled into a Deployment of warm standby worker Pods (`ateworker-gvisor` or `ateworker-microvm`) that host multiplexed actors. |

## Next Step

Proceed to [01. Concepts and Architecture](01-concepts-and-architecture.md) to see how these building blocks fit into Agent Substrate's lifecycle state machine and zero-trust data flows.
