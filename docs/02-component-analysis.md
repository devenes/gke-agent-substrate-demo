# 02. Component Analysis

This document breaks down every Agent Substrate v1.0.1 component running on GKE. For each component, it covers its role, deployment placement, network protocol, storage dependencies, and failure impact.

## 1. End-to-End System Topology

```mermaid
flowchart TB
    Client["Client Pod or kubectl ate proxy\n(SPIFFE PodCertificate + header: ate-target-actor)"]

    subgraph ControlPlane["Substrate Control Plane (ate-system-infra Node Pool)"]
        Router["atenet-router\n(Envoy + ext_proc + Request Parking)"]
        API["ate-api-server\n(gRPC Control API + OpenFGA AuthZ)"]
        Controller["ate-controller\n(Reconciles WorkerPool and SandboxConfig CRDs)"]
        Egress["atenet-egress\n(MITM TLS + EgressPolicy + Header Injection)"]
        CredProv["k8s-credential-provider\n(Atespace-to-Namespace Secret Policy)"]
        IDP["ate-idp-server\n(Actor JWT OIDC JWKS Discovery)"]
        PodCert["podcertcontroller\n(PodCertificate and ClusterTrustBundle Signer)"]
    end

    subgraph Database["State Store (ate-postgres Node Pool)"]
        PG[("PostgreSQL\nActors, Templates, Tags, Policies, Workers")]
    end

    subgraph WorkerNode["GKE Worker Node (ate-workers-gvisor or ate-workers-microvm)"]
        Atelet["atelet DaemonSet\n(OCI Bundle, Snapshot Streaming, Asset Cache)"]
        subgraph WorkerPod["Worker Pod (ateworker-gvisor or ateworker-microvm)"]
            Atunnel["atunnel\n(Ingress mTLS + Transparent Egress Redirect)"]
            Actor1["Actor A Sandbox\n(gVisor or microVM)"]
            Actor2["Actor B Sandbox\n(gVisor or microVM)"]
        end
    end

    subgraph Storage["Google Cloud Storage"]
        SnapBucket[("Snapshot Bucket\nPer-Actor Downscoped Tokens")]
        AssetBucket[("Assets Bucket\nmicroVM Binaries (atelet read-only)")]
    end

    ExtAPI["External HTTPS API\n(Approved by EgressPolicy)"]

    Client -->|"mTLS :443 or CONNECT :8444"| Router
    Router -->|"ResumeActor gRPC"| API
    API --> PG
    Controller -->|"Watch CRDs and Sync Workers"| API
    API -->|"Run / Restore / Suspend RPC"| Atelet
    Atelet -->|"Drive runsc or Cloud Hypervisor"| WorkerPod
    Atelet -->|"Downscoped GCS Token"| SnapBucket
    Atelet -->|"Read Runtime Assets"| AssetBucket
    Router -->|"mTLS :443 to Worker"| Atunnel
    Atunnel --> Actor1
    Atunnel --> Actor2
    Actor1 -->|"nftables REDIRECT"| Atunnel
    Atunnel -->|"mTLS CONNECT (Per-Actor Cert)"| Egress
    Egress -->|"Resolve Secret"| CredProv
    Egress -->|"Mint Actor JWT"| API
    Egress -->|"HTTPS + Injected Credential"| ExtAPI
    IDP -.->|"JWKS Verification"| ExtAPI
    PodCert -.->|"Issues Pod Certs"| ControlPlane
```

## 2. Component Inventory Matrix

| Component | K8s Workload Type | Target Node Pool | Primary Protocol / Port | State Held |
| :--- | :--- | :--- | :--- | :--- |
| `ate-api-server` | Deployment (`ate-system`) | `ate-system-infra` | gRPC over TLS (`api.ate-system.svc:443`) | Stateless (reads/writes PostgreSQL) |
| `postgres` | StatefulSet (`ate-system`) | `ate-postgres` | TCP `:5432` | Authoritative actor, template, tag, policy, and worker metadata |
| `ate-controller` | Deployment (`ate-system`) | `ate-system-infra` | K8s API watch + gRPC to `ate-api-server` | Reconciler cache only |
| `atelet` | DaemonSet (`ate-system`) | Worker nodes | Node gRPC + GCS HTTPS + OCI registry pull | Local sandbox binary cache and async snapshot staging disk |
| `ateworker-gvisor` | Deployment (per `WorkerPool`) | `ate-workers-gvisor` | `atunnel` mTLS `:443`, `/readyz` | Active gVisor sandboxes (`runsc`) |
| `ateworker-microvm` | Deployment (per `WorkerPool`) | `ate-workers-microvm` | `atunnel` mTLS `:443`, `/readyz`, `/dev/kvm` | Active Cloud Hypervisor microVMs + `virtiofsd` |
| `atenet-router` | Deployment (`ate-system`) | `ate-system-infra` | Envoy mTLS `:443`, CONNECT `:8444` | In-memory flight registry and request parking lot |
| `atenet-egress` | Deployment (`ate-system`) | `ate-system-infra` | Envoy mTLS CONNECT `:443` + MITM TLS | Short-lived cached actor JWTs and actor certs |
| `k8s-credential-provider` | Deployment (`ate-system`) | `ate-system-infra` | gRPC (from `atenet-egress` only), `/statusz` `:4040` | 10s Secret value cache, namespace policy ConfigMap |
| `ate-idp-server` | Deployment (`ate-system`) | `ate-system-infra` | HTTPS OIDC discovery + JWKS | Public signing keys from `actor-id-jwt-pool` Secret |
| `podcertificate-controller` | Deployment (`podcertificate-controller-system`) | `ate-system-infra` | K8s `certificates.k8s.io` APIs | CA pool Secrets for Pod and Service identity |

## 3. Component-by-Component Engineering Analysis

### 3.1 `ate-api-server` (Control Plane and Scheduler)

`ate-api-server` is the brain of Agent Substrate. It exposes the `substrate.ateapi.v1.Control` and `WorkerService` gRPC APIs.

**Key responsibilities:**
- **Actor lifecycle state machine:** Handles `CreateActor`, `ResumeActor`, `SuspendActor`, `RevertActor`, `UpdateActor`, and `DeleteActor` in PostgreSQL without writing to Kubernetes `etcd`.
- **Fast placement scheduler:** Tracks every registered `Worker` pod's remaining CPU, memory, actor limit (`--max-actors`, default 1000), sandbox class, runtime compatibility version, and pool labels. When an actor wakes up, `AssignWorkerStep` selects an eligible worker in milliseconds.
- **Embedded OpenFGA authorization:** Every incoming RPC passes through a gRPC interceptor that validates authentication (Kubernetes ServiceAccount JWT, OIDC JWT, or SPIFFE PodCertificate) and checks an embedded OpenFGA policy stored in PostgreSQL. Any RPC without an explicit rule fails closed with `PermissionDenied`.
- **Per-actor storage credential broker:** Includes the `objectstore-plugin` sidecar. Instead of giving `atelet` broad GCS permissions, `ate-api-server` exchanges credentials for the `ate-snapshot-transfer` GSA and downscopes each token to a single actor's storage prefix (`<bucket>/atespaces/<atespace>/actors/<actor-uid>/...`).
- **Actor identity issuer:** Mints short-lived per-actor X.509 certificates (carrying an `ActorIdentity` extension) and signed OIDC JWTs (for `atenet-egress` only; not even a global owner can mint actor credentials).

**Network boundary:** A Kubernetes `NetworkPolicy` in `ate-system` blocks connections to `api.ate-system.svc:443` except from Substrate components and pods in namespaces labeled `ate.dev/api-access=true`. Worker pods are never allowed to call `ate-api-server` directly.

### 3.2 `ate-controller` (Kubernetes CRD Reconciler)

`ate-controller` bridges declarative Kubernetes infrastructure objects to the Substrate Control Plane:

- Watches `WorkerPool` (`ate.dev/v1`) resources and reconciles each pool into a Kubernetes `Deployment` of worker Pods.
- Resolves each pool's `sandboxClasses[].configRef` against cluster-scoped `SandboxConfig` (`ate.dev/v1`) resources (or selects the class default annotated `sandboxconfig.ate.dev/is-class-default: "true"`).
- Adds a deletion-protection finalizer on any `SandboxConfig` in use by a `WorkerPool`.
- Syncs worker Pod creation, readiness, and termination state into `ate-api-server`'s `Worker` registry (`WORKER_STATE_ACTIVE`, `WORKER_STATE_UNAVAILABLE`, `WORKER_STATE_DRAINING`).
- Applies the fixed minimal Linux capability set on worker Pods (`9` capabilities for gVisor, `11` for microVM) and attaches the `ate.dev/sandboxClass=microvm:NoSchedule` toleration on microVM worker Pods.

### 3.3 `atelet` (Node Supervisor DaemonSet)

`atelet` runs on every worker node and handles all node-local execution steps:

- **Image pull and OCI bundle assembly:** Pulls digest-pinned container images (`image@sha256:...`) and prepares OCI bundles for actors.
- **Sandbox asset cache:** Watches resolved `SandboxConfig` resources, downloads pinned runtime binaries (such as `runsc`, `cloud-hypervisor`, `virtiofsd`, `kata-kernel`, and `kata-image`) from GCS, verifies their SHA-256 digests, caches them on disk, and writes `sandbox-runtimes.json` for each worker Pod.
- **KVM discovery:** Checks for `/dev/kvm` on the node and advertises the `ate.dev/kvm` extended resource so Kubernetes schedules microVM worker Pods only on KVM-capable nodes.
- **Snapshot streaming:** Receives downscoped per-actor GCS tokens from `ate-api-server`, streams checkpoints to local disk first (for fast async suspend), uploads them to GCS, and streams snapshots back during restore.
- **Projected `systemInfo` files:** Resolves `actorMetadata` (`actor-name`, `atespace`, `actor-uid`) and `trustBundle` (`egress-mitm.ate.dev`, `system-roots.ate.dev`) on the node and binds them read-only into each actor sandbox, refreshing trust bundles live on CA rotation.

### 3.4 `ateworker-gvisor` and `ateworker-microvm` (Sandbox Workers)

Worker Pods are ordinary Kubernetes Pods running an `ateworker` binary plus embedded `atunnel`. One Worker Pod can host multiple isolated actors at the same time up to its declared resource limits (`spec.template.resources.limits`) or `--max-actors`.

| Aspect | `ateworker-gvisor` (`gvisor` class) | `ateworker-microvm` (`microvm` class) |
| :--- | :--- | :--- |
| **Isolation mechanism** | Userspace application kernel (`runsc` syscall interception) | Hardware virtualization (Cloud Hypervisor + Kata guest kernel + `virtiofsd`) |
| **Node requirement** | Uniform x86 CPU (no E2), no GKE Sandbox enabled | x86 node with `/dev/kvm` (nested virtualization or bare metal) |
| **Memory overhead** | Low per-actor sentry overhead | Higher per-actor VMM + `virtiofsd` overhead; minimum 128 MiB guest RAM |
| **Per-container limits** | Sandbox-level cgroup only | Supports per-container CPU and memory limits inside one actor |
| **VOLUMES / ROOTFS snapshot format** | `runsc` filesystem checkpoint bundles (`fs/`, `rootfs/`) | Host-side tar archives of `virtio-fs` shares (kernel-version independent) |
| **MEMORY snapshot format** | gVisor Sentry checkpoint (memory + open sockets) | Cloud Hypervisor guest RAM + device state snapshot |
| **Worker pod Linux capabilities** | 9 fixed capabilities (`privileged: false`, `allowPrivilegeEscalation: false`) | 11 fixed capabilities (`SETPCAP`, `MKNOD`, `FSETID` added for `virtiofsd`) |

### 3.5 `atenet-router` (Ingress Router and Request Parking)

`atenet-router` combines Envoy with an `ext_proc` sidecar (`atenet router`).

**How ingress traffic flows:**
1. A client opens an mTLS connection to `atenet-router.ate-system.svc:443` (or `:8444` for HTTP `CONNECT` to non-default actor ports like `:9090`).
2. Envoy verifies the client's Kubernetes `PodCertificate` against the configured `--ingress-allowed-spiffe-ids` allowlist. Unlisted clients and plain HTTP requests are refused at the TLS handshake.
3. The `ext_proc` filter reads the `ate-target-actor: <atespace>/<actor>` header.
4. If the actor is `RUNNING`, Envoy forwards the request over mTLS to the worker Pod's `atunnel` ingress listener on port `443`.
5. If the actor is `SUSPENDED`, the router calls `ate-api-server`'s `ResumeActor` RPC, waits for `wakeupProbe` readiness, and forwards the request.
6. If the `WorkerPool` is temporarily full (`ResourceExhausted`), the router holds the request in its bounded **parking lot** (`--parked-request-max`, default `1024`) and retries with backoff until `--parked-request-budget` (default `5s`) elapses. Concurrent requests for the same actor share a single `ResumeActor` RPC flight.

```mermaid
flowchart TD
    Req["Inbound HTTP Request\n(header: ate-target-actor)"] --> Router["atenet-router\n(Envoy ext_proc)"]
    Router --> Resume["Call ate-api-server ResumeActor"]
    Resume --> Check{"Worker slot\navailable?"}

    Check -->|"Yes (OK)"| Route["Route directly to Worker Pod\n(zero parking slots used)"]
    Check -->|"No (ResourceExhausted\nor Unavailable)"| LotCheck{"Parking lot has room?\n(default max: 1024)"}

    LotCheck -->|"Lot full"| Shed["Return HTTP 503\n(router at capacity)"]
    LotCheck -->|"Slot available"| Park["Park request in flight registry\n(deduplicate concurrent calls per actor)"]

    Park --> Backoff["Retry ResumeActor with backoff\nuntil park budget (default: 5s)"]
    Backoff --> RetryResult{"Slot freed before\nbudget expires?"}

    RetryResult -->|"Yes"| Route
    RetryResult -->|"In-flight restore still running"| WaitLate["Wait up to budget + 4s\n(never cancel committed restore)"]
    WaitLate --> LateDone{"Restore finished\nin time?"}
    LateDone -->|"Yes"| Route
    LateDone -->|"No"| StillResuming["Return HTTP 503\n(actor is still resuming, retry)"]
    RetryResult -->|"No, budget expired"| BudgetOut["Return HTTP 503\n(no worker has room for the actor)"]
```

### 3.6 `atenet-egress` and `k8s-credential-provider` (Zero-Trust Egress)

Actors have no direct internet path. Inside the worker Pod, `nftables REDIRECT` sends all actor outbound TCP traffic into `atunnel`. `atunnel` wraps that connection in an mTLS `CONNECT` tunnel to `atenet-egress.ate-system.svc:443`, presenting the actor's short-lived X.509 certificate.

**Enforcement steps inside `atenet-egress`:**
1. Validates the actor certificate against `actor-id-ca-certs` (a cert-only Secret; `atenet-egress` never holds the CA signing key).
2. Confirms with `ate-api-server` that the certified UID matches a `RUNNING` actor and fetches its `EgressPolicy`.
3. Blocks loopback, link-local, unspecified, and cloud metadata IPs (`169.254.169.254`) after DNS resolution (hardened in `v1.0.1`), even under wildcard host rules.
4. For matching `https` rules, terminates TLS using a dynamically minted per-SNI leaf certificate signed by `egress-mitm.ate.dev` (trusted by the actor via its projected `systemInfo.trustBundle`).
5. Evaluates `replaceHeaders` effects:
   - `credentialUri`: Calls `k8s-credential-provider` over gRPC (protected by a NetworkPolicy allowing only `app: atenet-egress`). `k8s-credential-provider` checks `k8s-credential-provider-namespace-policy` (default-deny) to confirm the actor's `Atespace` may read Secrets from the target Kubernetes namespace, fetches the Secret (cached 10s), and returns the value.
   - `actorJwt`: Calls `ate-api-server`'s `MintActorJwt` RPC and caches the token until one-third of its lifetime remains.
6. Opens a fresh TLS connection to the external origin with the injected header.

### 3.7 `ate-idp-server` and `podcertcontroller` (Identity Plane)

- **`ate-idp-server`:** Publishes the OIDC discovery document (`/.well-known/openid-configuration`) and public JWKS for the `actor-id-jwt-pool` signing keys. External APIs and AI gateways verify per-actor JWTs (`sub: actor/<atespace>/<actor-name>`) against this endpoint without trusting the untrusted sandbox. Key rotation runs without downtime via `kubectl ate admin add-jwt-key`, `activate-jwt-key`, and `remove-jwt-key`.
- **`podcertcontroller`:** Implements the `podidentity.podcert.ate.dev/identity` and `servicedns.podcert.ate.dev/identity` signers on top of Kubernetes 1.37 `PodCertificateRequest` and `ClusterTrustBundle` APIs. This gives every Substrate component and authorized client pod short-lived SPIFFE X.509 credentials automatically.

## 4. Failure Impact Analysis

| Failed Component | Immediate User Impact | Recovery Behavior |
| :--- | :--- | :--- |
| One worker Pod deleted (unplanned) | Actors on that pod receive `SIGTERM` and have a 30-minute window to suspend. Unsuspended actors move to `ACTOR_STATE_CRASHED`. | Run `kubectl ate revert actor` to restore from the last durable GCS snapshot, then resume. |
| `ate-api-server` pod restart | Brief `Unavailable` errors on `ResumeActor`; `atenet-router` parks requests up to 5s automatically. | Already-running actors keep serving traffic; parked requests succeed once a replica answers. |
| `k8s-credential-provider` unreachable | Egress rules with `credentialUri` fail closed with HTTP `503` (retryable). `actorJwt` rules keep working. | Automatic gRPC channel reconnect once the provider Deployment returns. |
| `atenet-router` rolling restart | Envoy drains gracefully (`preStop` marker waits for in-flight and parked requests to complete). | New connections land on healthy replicas. |
| PostgreSQL outage | Cannot create, resume, or suspend actors; active actors keep running on their current workers. | Control plane resumes once PostgreSQL returns; use Cloud SQL for production HA. |

## Next Step

Read [03. Infrastructure and Capacity Math](03-infrastructure-and-capacity-math.md) to review every Terraform resource, GKE 1.37 constraint, IAM grant, and node sizing calculation.
