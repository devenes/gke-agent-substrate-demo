# 01. Concepts and Architecture

This guide explains why AI agents need a new execution layer on Kubernetes and how Agent Substrate solves that problem on Google Kubernetes Engine (GKE). New to gVisor, microVMs, SPIFFE mTLS, or Workload Identity Federation? Start with [00. Foundations and Prerequisites](00-foundations-and-prerequisites.md).

## 1. Why Standard Kubernetes Pods Struggle With AI Agents

Standard Kubernetes works well for long-running web services and batch jobs. Autonomous AI agents behave very differently.

An AI agent spends most of its lifetime waiting. It waits for LLM responses, human approvals, webhook triggers, or scheduled follow-ups. When work arrives, the agent runs for a few hundred milliseconds or a few seconds, updates its files and memory, and goes idle again.

Running one Kubernetes Pod per agent hits four hard limits:

| Limit Area | Standard Kubernetes (1 Pod per Agent) | Agent Substrate on GKE |
| :--- | :--- | :--- |
| **Idle compute cost** | Idle Pods still hold CPU, memory, and IP addresses. | Idle Actors suspend to GCS snapshots and use 0 CPU and 0 RAM. |
| **Control plane scale** | `etcd` and kube-apiserver cannot track millions of Pod create and delete cycles per minute. | Actors live in PostgreSQL behind `ate-api-server`, off the Kubernetes `etcd` path. |
| **Wakeup latency** | Scheduling a Pod, pulling an image, and booting a container takes seconds. | Restoring a warm memory snapshot onto a standby Worker takes under 500ms. |
| **State across sessions** | Pods are ephemeral. You must build custom volume or database sync logic. | Memory (RAM), root filesystem, and durable volumes checkpoint automatically. |

### Agent Sandbox vs Agent Substrate on GKE

GKE provides two complementary agent isolation models:

- **Agent Sandbox on GKE:** Maps one agent session to one isolated Pod (using GKE Sandbox / gVisor). Use it when you need direct PodSpec features, GKE Autopilot, or GPU passthrough.
- **Agent Substrate on GKE:** Decouples logical agent sessions (**Actors**) from physical Kubernetes Pods (**Workers**). Use it for high-density CPU-based agents (coding assistants, browser sandboxes, MCP tool servers, long-lived chat sessions) that suspend between prompts and need sub-second resume.

## 2. Core Resource Model

Agent Substrate splits its API into two clear groups:

1. **Cluster infrastructure resources (Kubernetes CRDs under `ate.dev/v1`):** Managed by platform admins with `kubectl` and GitOps.
   - `WorkerPool`: Defines a warm fleet of standby worker Pods backed by a Kubernetes Deployment.
   - `SandboxConfig`: Cluster-scoped resource pinning sandbox runtime binary URLs and SHA-256 checksums (`gvisor` or `microvm`).
   - `CSIDriverConfig`: Registers external CSI storage drivers for preview external volumes.
2. **Workload and tenant resources (Substrate gRPC API stored in PostgreSQL):** Managed by developers or agent runtimes with `kubectl ate`.
   - `Atespace`: Global logical tenant boundary. Separate from Kubernetes namespaces.
   - `ActorTemplate`: Immutable blueprint for an agent (digest-pinned container images, resource limits, volumes, wakeup probe, snapshot policy, `workerSelector`).
   - `Actor`: One stateful agent instance addressed by `(atespace, name)`.
   - `Tag`: Named, durable copy of a suspended actor's snapshot. Can stay private to an atespace or be published for other atespaces.
   - `EgressPolicy`: Per-actor outbound allowlist and out-of-band credential injection rules. Default is deny-all.
   - `AccessPolicy`: OpenFGA role bindings (`owner`, `editor`, `viewer`) at global or atespace scope.

```mermaid
flowchart LR
    subgraph K8s["Kubernetes API (etcd, kubectl)"]
        SC["SandboxConfig\n(gvisor-default / microvm)"]
        WP["WorkerPool\n(metadata.labels: workload=workshop-gvisor)"]
        DEP["Deployment of Worker Pods\n(ateworker-gvisor or ateworker-microvm)"]
        SC --> WP --> DEP
    end

    subgraph SubAPI["Substrate Control Plane API (PostgreSQL, kubectl ate)"]
        AS["Atespace\n(tenant-alpha)"]
        AP["AccessPolicy\n(OpenFGA roles)"]
        AT["ActorTemplate\n(workerSelector matches WorkerPool labels)"]
        GS["Golden Snapshot\n(Captured once on template creation)"]
        AC["Actor\n(tenant-alpha/lab1-agent)"]
        EP["EgressPolicy\n(Allowlist + Secret/JWT injection)"]
        TG["Tag\n(Reusable point-in-time snapshot)"]

        AS --> AP
        AS --> AT
        AT --> GS
        AT --> AC
        AC --> EP
        AC --> TG
    end

    AT -.->|"workerSelector.matchLabels"| WP
    AC -.->|"Placed onto active Worker"| DEP
```

### Important Naming and Scoping Rules

- **Atespaces are not Kubernetes namespaces.** You can use the same name for clarity, but they are separate objects. You must create an atespace before creating any template or actor inside it.
- **ActorTemplates are immutable.** To roll out a new container image or resource limit, create a new template (for example `stateful-agent-v2`) and update suspended actors with `kubectl ate update actor --template`.
- **Container images require SHA-256 digests.** `ActorTemplate` admission rejects floating tags such as `:latest` or `:v1`. Always pass `image@sha256:...`.
- **Worker selection uses `WorkerPool.metadata.labels`.** Labels under `WorkerPool.spec.template.labels` apply only to Kubernetes Pods and do not affect actor placement.

## 3. Golden Snapshots

When you create an `ActorTemplate`, Agent Substrate does not wait for the first user request to cold-boot the container.

By default, the template controller runs a temporary "golden actor" once, waits for its `wakeupProbe` to return HTTP 200 (or waits 20 seconds if no probe is set), captures a **Golden Snapshot** at the template's `preferredFidelity`, and stores it in GCS.

Every new actor created from that template starts in `ACTOR_STATE_SUSPENDED` pointing at the shared Golden Snapshot. Heavy startup tasks (importing Python libraries, initializing caches, opening local listeners) happen once per template instead of once per agent.

Because every actor starts from the same checkpointed RAM, you must never inject per-actor identity as an environment variable (it would freeze the golden actor's values). Instead, mount a `systemInfo.actorMetadata` volume. `atelet` binds fresh read-only files (`/run/ate/actor-name`, `/run/ate/atespace`, `/run/ate/actor-uid`) for each actor on every resume.

## 4. Actor Lifecycle and the Seven States

An actor moves through seven explicit states tracked in PostgreSQL:

```mermaid
stateDiagram-v2
    [*] --> ACTOR_STATE_SUSPENDED: CreateActor (points to Golden Snapshot or Tag)

    ACTOR_STATE_SUSPENDED --> ACTOR_STATE_RESUMING: ResumeActor (API or atenet-router wakeup)
    ACTOR_STATE_RESUMING --> ACTOR_STATE_RUNNING: Restore complete + wakeupProbe HTTP 200
    ACTOR_STATE_RESUMING --> ACTOR_STATE_CRASHED: Restore error or wakeupProbe timeout

    ACTOR_STATE_RUNNING --> ACTOR_STATE_SUSPENDING: SuspendActor (async or --mode=sync)
    ACTOR_STATE_SUSPENDING --> ACTOR_STATE_SUSPENDED: Checkpoint saved + worker slot freed
    ACTOR_STATE_RUNNING --> ACTOR_STATE_CRASHED: Worker pod deleted after grace window or OOM

    ACTOR_STATE_CRASHED --> ACTOR_STATE_REVERTING: RevertActor (discard crashed state)
    ACTOR_STATE_RUNNING --> ACTOR_STATE_REVERTING: RevertActor (rollback to last external snapshot)
    ACTOR_STATE_SUSPENDED --> ACTOR_STATE_REVERTING: RevertActor (discard node-local snapshot)
    ACTOR_STATE_REVERTING --> ACTOR_STATE_SUSPENDED: Pointed back to last durable GCS snapshot

    ACTOR_STATE_SUSPENDED --> ACTOR_STATE_DELETING: DeleteActor
    ACTOR_STATE_RUNNING --> ACTOR_STATE_DELETING: DeleteActor
    ACTOR_STATE_CRASHED --> ACTOR_STATE_DELETING: DeleteActor
    ACTOR_STATE_DELETING --> [*]
```

### Suspend Modes: Async vs Sync

- **Default (async) suspend (`kubectl ate suspend actor`):** Checkpoints the actor to the node's local disk and frees the worker slot immediately. `atelet` uploads the snapshot to GCS in the background. If the actor wakes up quickly on the same node, it restores from local disk.
- **Synchronous suspend (`--mode=sync`):** Blocks until the snapshot finishes uploading to GCS. Use `--mode=sync` before node drains or when you need immediate durable persistence.

## 5. Snapshot Fidelity Modes

Every `ActorTemplate` chooses one of three snapshot fidelity modes via `snapshotConfig.preferredFidelity`:

| Fidelity Mode | Process RAM | Root Filesystem Writes | `durableDir` Volumes | Resume Behavior | Typical Use Case |
| :--- | :---: | :---: | :---: | :--- | :--- |
| `SNAPSHOT_FIDELITY_MEMORY` (default) | Saved | Saved | Saved | Warm resume from exact instruction pointer; open listeners stay ready. | Interactive coding agents, notebooks, stateful HTTP agents. |
| `SNAPSHOT_FIDELITY_ROOTFS` | Reset | Saved | Saved | Cold process boot on top of saved container rootfs and volumes. | Agents that install packages at runtime but do not need RAM state. |
| `SNAPSHOT_FIDELITY_VOLUMES` | Reset | Reset | Saved | Clean image rootfs cold boot with persistent workspace directory. | Stateless runners with durable project files, minimal GCS footprint. |

## 6. On-Demand Wakeup Flow

Clients never track which worker Pod hosts an actor. They send standard HTTP, gRPC, or WebSocket traffic to `atenet-router` with the header `ate-target-actor: <atespace>/<actor>`.

```mermaid
sequenceDiagram
    autonumber
    participant Client as Client (SPIFFE mTLS)
    participant Router as atenet-router (Envoy + ext_proc)
    participant API as ate-api-server (PostgreSQL)
    participant Atelet as atelet (Worker Node)
    participant Worker as ateworker + atunnel
    participant GCS as GCS Snapshot Bucket

    Client->>Router: POST /step (header: ate-target-actor: tenant-alpha/lab1-agent)
    Router->>Router: Validate client PodCertificate SPIFFE ID
    Router->>API: gRPC ResumeActor(tenant-alpha/lab1-agent)
    API->>API: Select warm Worker matching workerSelector and capacity
    API->>API: Mint short-lived downscoped GCS token for actor prefix
    API->>Atelet: Restore(actor, worker, snapshot location, downscoped token)
    Atelet->>GCS: Stream memory, rootfs, and durableDir snapshot
    GCS-->>Atelet: Snapshot bytes
    Atelet->>Worker: Restore gVisor or microVM sandbox
    Worker->>Worker: Poll wakeupProbe GET /readyz (1ms loop) -> HTTP 200
    Worker-->>Atelet: Actor RUNNING
    Atelet-->>API: Restore complete (Worker Pod IP)
    API-->>Router: Actor RUNNING on Worker Pod IP
    Router->>Worker: Forward POST /step over mTLS (:443)
    Worker-->>Router: HTTP 200 JSON (memory=3, rootfs=3, volume=3)
    Router-->>Client: HTTP 200 JSON
```

## 7. Zero-Trust Security Model

Agent Substrate assumes every actor runs untrusted, prompt-injected, or hostile code. Five security boundaries hold even when multiple tenants share physical GKE nodes:

1. **Always sandboxed:** Plain Linux containers are rejected. Every actor runs in a gVisor (`runsc`) or Cloud Hypervisor microVM sandbox.
2. **Per-actor cryptographic identity:** Active actors receive a short-lived X.509 certificate signed by the cluster's Actor ID CA. The egress gateway can also mint per-actor OIDC JWTs on demand.
3. **Zero credentials inside the sandbox:** API keys, cloud tokens, and actor JWTs never sit in container environment variables or files. `atenet-egress` injects credentials into approved outbound HTTPS requests outside the sandbox.
4. **Default-deny networking:** Actors start with a private network stack, no lateral actor-to-actor access, no Kubernetes API access, no cloud metadata access, and all outbound traffic blocked unless an `EgressPolicy` permits it.
5. **Per-actor downscoped storage tokens:** `atelet` holds zero IAM roles on the GCS snapshot bucket. On every suspend or restore, `ate-api-server` mints a short-lived token scoped strictly to that single actor's object prefix.

## Next Step

Read [02. Component Analysis](02-component-analysis.md) to inspect every binary, control-plane service, network hop, and security boundary inside Agent Substrate.
