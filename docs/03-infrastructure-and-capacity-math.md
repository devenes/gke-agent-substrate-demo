# 03. Infrastructure and Capacity Math

This document explains the Terraform design in [`terraform/`](../terraform/) and the sizing rules behind our GKE Standard cluster, isolated node pools, IAM bindings, and WorkerPool capacities.

## 1. Strict Two-Layer Separation

This repository keeps cloud infrastructure and Kubernetes workloads in two completely separate layers:

| Layer | Directory / Tooling | Provider / Mechanism | What It Owns |
| :--- | :--- | :--- | :--- |
| **Layer 1: Cloud Infrastructure** | [`terraform/`](../terraform/) | `hashicorp/google` and `hashicorp/google-beta` (`~> 8.0`) only. Zero `kubernetes` or `helm` providers. | Required GCP APIs, custom VPC, secondary Pod/Service ranges, Cloud NAT, private GKE Standard 1.37+ nodes, GCS snapshot bucket, GCS sandbox assets bucket, Artifact Registry repo, least-privilege IAM + Workload Identity Federation, and 4 specialized node pools. |
| **Layer 2: Substrate & Workshop Workloads** | [`scripts/`](../scripts/), [`manifests/`](../manifests/), [`Makefile`](../Makefile) | `ate-setup` (v1.0.1 pre-built images), `kubectl`, Kustomize, and `kubectl ate` | Agent Substrate control plane (`ate-system`), `SandboxConfig`s, `WorkerPool` CRDs, workshop Secrets and client pods, `Atespace`s, `ActorTemplate`s, `Actor`s, `EgressPolicy`s, and `AccessPolicy`s. |

Why separate them? Mixing Kubernetes providers into Terraform creates brittle state dependencies when upgrading clusters or running `terraform destroy`. Instead, `terraform -chdir=terraform output -raw substrate_env_exports` exports exact values for [`scripts/install-substrate.sh`](../scripts/install-substrate.sh).

## 2. GKE Infrastructure Topology

```mermaid
flowchart TB
    subgraph GCP["GCP Project (Custom VPC + Cloud NAT + Artifact Registry)"]
        GCS1["GCS Snapshot Bucket\n(ate-api-server + ate-snapshot-transfer GSA only)\natelet has ZERO roles here"]
        GCS2["GCS Sandbox Assets Bucket\n(atelet objectViewer read-only)"]
        AR["Artifact Registry\n(stateful-agent, tool-runner, router-client)"]

        subgraph GKE["GKE Standard 1.37+ (Dataplane V2 + Workload Identity + PodCertificate APIs)"]
            subgraph PoolSys["Node Pool: ate-system-infra (1x e2-standard-4)"]
                SysDesc["Label & Taint: ate.dev/workloadType=ate-system-infra:NoSchedule\nRuns: ate-api-server, atecontroller, atenet-router,\natenet-egress, k8s-credential-provider, ate-idp-server"]
            end

            subgraph PoolPG["Node Pool: ate-postgres (1x e2-standard-4)"]
                PGDesc["Label & Taint: ate.dev/workloadType=ate-postgres:NoSchedule\nRuns: PostgreSQL state store (requests 2 vCPUs)"]
            end

            subgraph PoolGVisor["Node Pool: ate-workers-gvisor (2x c3-standard-4)"]
                GVDesc["Label: ate.dev/pool-role=worker-gvisor\nUniform x86 CPU (no E2), no GKE Sandbox,\nauto_upgrade=false, no Spot, high-density sysctls\nRuns: atelet + ateworker-gvisor pools"]
            end

            subgraph PoolMicroVM["Node Pool: ate-workers-microvm (1x c3-standard-4)"]
                MVDesc["Label: ate.dev/pool-role=worker-microvm\nTaint: ate.dev/sandboxClass=microvm:NoSchedule\nNested virtualization (/dev/kvm -> ate.dev/kvm),\nauto_upgrade=false, no Spot, high-density sysctls\nRuns: atelet + ateworker-microvm pool"]
            end
        end
    end

    PoolSys --> PoolPG
    PoolSys --> GCS1
    PoolGVisor --> GCS2
    PoolMicroVM --> GCS2
    PoolGVisor --> AR
    PoolMicroVM --> AR
```

## 3. Mandatory GKE Rules Enforced by Terraform

Agent Substrate v1.0.1 has strict GKE requirements. Violating any of them causes subtle failures during install or runtime. Every rule below is encoded directly in [`terraform/gke.tf`](../terraform/gke.tf):

1. **GKE Standard 1.37+ on control plane AND every node pool:**
   Agent Substrate requires Kubernetes `PodCertificateRequest` and `ClusterTrustBundle` APIs (`certificates.k8s.io/v1` and `v1beta1`). Both the cluster control plane and every node pool (`kubelet`) must run 1.37 or newer.
2. **Release channel must not be `EXTENDED`:**
   Terraform enables `certificates.k8s.io/v1beta1/podcertificaterequests` and `clustertrustbundles` via `enable_k8s_beta_apis`. GKE rejects beta APIs on the `EXTENDED` channel, so [`terraform/variables.tf`](../terraform/variables.tf) enforces `RAPID`, `REGULAR`, or `STABLE`.
3. **Dataplane V2 (`ADVANCED_DATAPATH`) and private nodes (`enable_private_nodes = true`):**
   Dataplane V2 enforces the `ate-system` and `k8s-credential-provider` Kubernetes `NetworkPolicy` boundaries. Nodes launch with internal IPs only (`initial_node_count = 0` avoids creating a throwaway default node pool on GKE 1.36.4+), routing outbound egress through Cloud NAT while leaving the control plane endpoint reachable for workstation `kubectl` access.
4. **Never use E2 machines for worker pools:**
   Compute Engine E2 VMs run on mixed underlying CPU architectures across nodes. Because gVisor memory checkpoints depend on consistent CPU feature sets, E2 nodes break snapshot portability. [`terraform/variables.tf`](../terraform/variables.tf) rejects `e2-*` worker machine types at plan time, and both worker pools default to `c3-standard-4` (uniform Intel Sapphire Rapids x86).
5. **Do not enable GKE Sandbox (`sandbox_config { sandbox_type = "gvisor" }`) on worker pools:**
   Agent Substrate installs and controls its own `runsc` runtime inside `ateworker-gvisor` Pods. Enabling GKE Sandbox on those nodes blocks Agent Substrate workers from starting.
6. **Disable `auto_upgrade` and avoid Spot VMs on worker pools:**
   When GKE deletes a worker Pod during an unplanned upgrade or Spot preemption, actors on that node receive `SIGTERM` and must suspend within 30 minutes or transition to `ACTOR_STATE_CRASHED`. Worker pools set `auto_upgrade = false` and use on-demand VMs. Upgrades follow the controlled rolling upgrade runbook instead.
7. **Enable nested virtualization for microVM workers:**
   Cloud Hypervisor needs `/dev/kvm` on x86 nodes. `ate-workers-microvm` sets `advanced_machine_features { enable_nested_virtualization = true }` and applies the taint `ate.dev/sandboxClass=microvm:NoSchedule`, which matches the built-in toleration added by `ate-controller`.
8. **Tune Linux `sysctls` for high sandbox density:**
   Container-Optimized OS defaults (`net.ipv4.neigh.default.gc_thresh3 = 1024`, `fs.inotify.max_user_instances = 128`) break when running hundreds of concurrent sandboxes per node. Both worker pools set:
   - `net.ipv4.neigh.default.gc_thresh1 = 4096`
   - `net.ipv4.neigh.default.gc_thresh2 = 16384`
   - `net.ipv4.neigh.default.gc_thresh3 = 32768`
   - `fs.inotify.max_user_instances = 65536`
   - `fs.inotify.max_user_watches = 1048576`

## 4. Node Pool Specification Table

| Node Pool | Machine Type | Count | Labels | Taints | Purpose |
| :--- | :--- | :---: | :--- | :--- | :--- |
| `ate-system-infra` | `e2-standard-4` (4 vCPU, 16 GB) | 1 | `ate.dev/workloadType=ate-system-infra` | `ate.dev/workloadType=ate-system-infra:NoSchedule` | Isolates `ate-api-server`, `ate-controller`, `atenet-router`, `atenet-egress`, `ate-idp-server`, `podcertcontroller`, and `k8s-credential-provider`. |
| `ate-postgres` | `e2-standard-4` (4 vCPU, 16 GB) | 1 | `ate.dev/workloadType=ate-postgres` | `ate.dev/workloadType=ate-postgres:NoSchedule` | Isolates bundled PostgreSQL (which requests 2 full vCPUs; a 2-vCPU VM cannot fit it after GKE daemons). |
| `ate-workers-gvisor` | `c3-standard-4` (4 vCPU, 16 GB) | 2 | `ate.dev/pool-role=worker-gvisor`, `ate.dev/vm-family=c3` | None | Hosts `workshop-gvisor`, `workshop-shared`, and `workshop-parking` WorkerPools (`auto_upgrade=false`). |
| `ate-workers-microvm` | `c3-standard-4` (4 vCPU, 16 GB, nested virt) | 1 | `ate.dev/pool-role=worker-microvm`, `ate.dev/vm-family=c3` | `ate.dev/sandboxClass=microvm:NoSchedule` | Hosts `workshop-microvm` WorkerPool with `/dev/kvm` (`auto_upgrade=false`). Toggle off with `enable_microvm_pool = false`. |

## 5. Least-Privilege IAM and Threat Model Mapping

[`terraform/iam.tf`](../terraform/iam.tf) implements the exact v1.0.1 least-privilege IAM model from `ai-on-gke/substrate-gke`:

| Principal | Resource Scope | Granted Roles | Why |
| :--- | :--- | :--- | :--- |
| `ate-gke-node` GSA | Project | `roles/container.defaultNodeServiceAccount` | Replaces Compute Engine default SA (which often holds Project Editor). |
| `ate-gke-node` GSA | Artifact Registry repo | `roles/artifactregistry.reader` | Pulls control-plane and workshop node images only from this repo. |
| `ate-api-server` WIF KSA | `ate-snapshot-transfer` GSA | `roles/iam.serviceAccountTokenCreator` | Mints short-lived, prefix-downscoped GCS tokens for every actor snapshot transfer. |
| `ate-api-server` WIF KSA | Snapshot GCS bucket | `roles/storage.objectAdmin`, `roles/storage.bucketViewer` | Copies snapshots when creating `Tag`s and deletes unreferenced snapshots. |
| `ate-snapshot-transfer` GSA | Snapshot GCS bucket | `roles/storage.objectAdmin`, `roles/storage.bucketViewer` | Backing identity for downscoped per-actor GCS snapshot tokens. |
| `atelet` WIF KSA | Sandbox Assets GCS bucket (`<bucket>-assets`) | `roles/storage.objectViewer` | Downloads pinned microVM guest binaries (`cloud-hypervisor`, `virtiofsd`, kernel, rootfs). |
| `atelet` WIF KSA | Artifact Registry repo | `roles/artifactregistry.reader` | Pulls actor container images when assembling OCI bundles. |
| `atelet` WIF KSA | Snapshot GCS bucket | **None (0 roles)** | Prevents a compromised worker node from reading or tampering with another tenant's snapshots (Threat Model T-08 and T-36). |

## 6. Capacity and Oversubscription Math

Understanding how `WorkerPool` limits and `ActorTemplate` limits interact prevents scheduling surprises.

### 6.1 Worker Capacity vs Pod Requests

- **Kubernetes scheduler** packs worker Pods onto GKE nodes using `WorkerPool.spec.template.resources.requests`.
- **Agent Substrate scheduler (`ate-api-server`)** calculates each worker's actor budget from `WorkerPool.spec.template.resources.limits` minus the worker's own overhead.
- **Each placed actor** deducts `ActorTemplate.resources.limits` (plus per-actor VMM overhead on microVM) from its assigned worker's remaining budget.

### 6.2 Workshop Pool Sizing Breakdown

Our two `c3-standard-4` nodes in `ate-workers-gvisor` provide roughly `7.8 vCPU` and `28 GiB` allocatable memory combined:

| WorkerPool | Replicas | Pod Requests (Each) | Pod Limits (Each) | Actor Size | Concurrent Actors per Pool | Workshop Labs |
| :--- | :---: | :--- | :--- | :--- | :---: | :--- |
| `workshop-gvisor` | 2 | `500m` CPU, `2Gi` RAM | `2` CPU, `2Gi` RAM | `500m` CPU, `512Mi` RAM | Up to 6 active (12+ multiplexed) | Labs 1, 2, 3, 6, 7 |
| `workshop-shared` | 2 | `500m` CPU, `2Gi` RAM | `2` CPU, `2Gi` RAM | `500m` CPU, `512Mi` RAM | Up to 6 active across 2 templates | Lab 4 |
| `workshop-parking` | 2 | `250m` CPU, `1Gi` RAM | `1` CPU, `1Gi` RAM | `1000m` CPU, `512Mi` RAM | Exactly 2 active (forces parking at 3+) | Lab 5 |
| `workshop-microvm` | 2 | `500m` CPU, `1536Mi` RAM | `2` CPU, `1536Mi` RAM | `1000m` CPU, `512Mi` RAM | 2 active (1 actor per worker + VMM overhead) | Lab 8 |

### 6.3 Why Multiplexing Saves Compute

Assume a team supports 500 interactive coding agent sessions, where each session needs `500m` CPU and `512Mi` RAM when active, and is actively thinking or running tools 5% of the time (25 concurrent active agents on average, peaking at 40):

- **1 Pod per Agent (Standard Kubernetes):** Needs $500 \times 512\text{Mi} = 256\text{ GiB}$ RAM and $250\text{ vCPU}$ allocated continuously (~18 nodes of `c3-standard-16`).
- **Agent Substrate (Oversubscribed Warm Pool):** Sizes a warm `WorkerPool` for peak concurrency (`40` active slots = `20 vCPU`, `25 GiB` RAM with headroom, about 2 nodes of `c3-standard-16`), while the other 460 idle actors sit suspended in GCS at standard object storage cost (about \$0.02 per GiB-month). That represents roughly a **9x to 10x reduction in compute footprint**.

## 7. Estimated Workshop GCP Cost and State Management

The default 5-node workshop topology in `us-central1` runs on-demand VMs plus GKE Standard cluster management, Cloud NAT, and boot disks:

| Component | Default Sizing | Approx. On-Demand Rate (`us-central1`) |
| :--- | :--- | :--- |
| GKE Standard zonal cluster | 1 cluster | ~\$0.10 / hour (first zonal cluster covered by free tier per billing account) |
| `ate-system-infra` + `ate-postgres` | 2x `e2-standard-4` | ~\$0.27 / hour combined |
| `ate-workers-gvisor` | 2x `c3-standard-4` | ~\$0.42 / hour combined |
| `ate-workers-microvm` (Lab 8) | 1x `c3-standard-4` | ~\$0.21 / hour (set `enable_microvm_pool = false` to skip) |
| Cloud NAT + Hyperdisk/PD + GCS | 400 GiB disks + small snapshots | ~\$0.08 / hour |
| **Total (all 8 labs enabled)** | **5 nodes** | **~\$1.00 - \$1.10 / hour** |

Always run `make labs-clean && make substrate-uninstall && make infra-down` after finishing a workshop session so compute charges stop immediately. For shared team environments, copy [`terraform/backend.tf.example`](../terraform/backend.tf.example) to `terraform/backend.tf` to store Terraform state in a versioned GCS bucket.

> [!NOTE]
> **Regional `SSD_TOTAL_GB` Quota and Bundled PostgreSQL:** Agent Substrate's bundled PostgreSQL StatefulSet requests a `500Gi` PVC. On standard GCP projects with the default `500 GB` regional `SSD_TOTAL_GB` quota, provisioning that PVC on `standard-rwo` (`pd-balanced`) fails with `QUOTA_EXCEEDED` once node boot disks are counted. [`scripts/install-substrate.sh`](../scripts/install-substrate.sh) defaults `--ateapi-postgres-storage-class=standard` (`pd-standard`, which uses the `4096 GB` `DISKS_TOTAL_GB` quota) so workshops deploy cleanly without a quota increase. For production clusters with raised SSD quota or C4/N4 nodes, override with `ATE_API_POSTGRES_STORAGE_CLASS=standard-rwo` (or `dynamic-rwo`, or use Cloud SQL).

## Next Step

Proceed to [04. Hands-On Labs Step-by-Step Guide](04-labs-step-by-step-guide.md) to run all 8 workshop demos end to end.
