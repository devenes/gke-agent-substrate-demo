# 07. Advanced Production Patterns

The 8 workshop labs prove Agent Substrate's core primitives on a compact 5-node GKE cluster. This guide covers the architecture, security hardening, AI agent integration, observability, and cost engineering patterns needed when moving from a workshop demo to production on GKE.

## 1. Production State Store: Cloud SQL HA and `size10` Tuning

In the workshop, `ate-setup` deploys a single-pod bundled PostgreSQL StatefulSet onto `ate-postgres`. In production, PostgreSQL is the authoritative source of truth for every `Atespace`, `ActorTemplate`, `Actor`, `Tag`, `EgressPolicy`, and `Worker` placement decision.

### Recommended Production Pattern
1. **Replace bundled PostgreSQL with Cloud SQL for PostgreSQL (Regional HA):**
   - Enable Private Service Access (PSA) or Private Service Connect (PSC) inside your GKE VPC so database traffic never traverses the public internet.
   - Authenticate `ate-api-server` via Cloud SQL IAM Authentication using Workload Identity Federation (`ateapi.postgres.cloudsql.gsa` + `ateapi.postgres.cloudsql.iamAuth: true` in `ate-setup` config), eliminating static database passwords.
   - Separate migration/DDL credentials (`ateapi.postgres.owner.*`) from runtime read/write traffic (`ateapi.postgres.readWrite.*`).
2. **If running self-managed PostgreSQL in-cluster:**
   - Pass `--cluster-size=size10` to `ate-setup` to tune `postgresql.conf` (`max_connections`, `shared_buffers`), `ate-api-server` connection pools, and `podcertificate-controller` API QPS limits.
   - Use regional SSD quota with `--ateapi-postgres-storage-class=standard-rwo` (or `dynamic-rwo` on C4/N4 nodes) and automated VolumeSnapshots.

## 2. High Availability and Zero-Downtime Worker Node Upgrades

Worker node pools intentionally disable GKE `auto_upgrade` (`auto_upgrade = false` in [`terraform/gke.tf`](../terraform/gke.tf)) and avoid Spot VMs because sudden Pod termination crashes active actors after the 30-minute grace window.

### Controlled Worker Pool Rolling Upgrade Runbook
1. **Provision a replacement node pool** (blue/green upgrade) with the target GKE node version, matching `sysctls`, uniform x86 CPU family, and labels (`ate.dev/pool-role`).
2. **Create or scale a matching `WorkerPool` replica set** onto the new nodes and wait until `kubectl ate get workers` reports `WORKER_STATE_ACTIVE`.
3. **Cordon the old GKE nodes** (`kubectl cordon <node>`) so no new worker Pods land on them.
4. **Drain running actors cleanly:** List active actors placed on the old worker Pods (`kubectl ate get actors -A -o json`), suspend them with `--mode=sync` (guaranteeing snapshots finish uploading to GCS before termination), and let inbound requests wake them transparently onto the new workers.
5. **Delete the old node pool** once zero actors remain on its workers.

```mermaid
flowchart LR
    OldPool["Old Worker Node Pool\n(GKE 1.37.x)"] -->|"1. Cordon old nodes"| NewPool["New Worker Node Pool\n(GKE 1.37.y)"]
    NewPool -->|"2. Warm WorkerPool Active"| Ready["New Workers Ready"]
    OldPool -->|"3. Suspend actors --mode=sync"| GCS[("GCS Snapshot Bucket")]
    GCS -->|"4. On-demand wakeup via atenet-router"| Ready
    OldPool -.->|"5. Delete drained old pool"| Gone["Retired"]
```

## 3. Connecting Real AI Agents (ADK, LangGraph, MCP) to Gemini and Vertex AI

Agent Substrate imposes no SDK lock-in: any HTTP, gRPC, or WebSocket AI agent (Google ADK, LangGraph, CrewAI, coding sandboxes, or MCP servers) runs inside an actor container. The key production rule is **zero secrets inside the sandbox**.

### Pattern A: Out-of-Band API Key Injection (Gemini API / External LLM Providers)
Store your Gemini API key or third-party model key in Kubernetes Secrets or **Google Cloud Secret Manager** (using the `secretmanager.googleapis.com` credential provider plugin):

```yaml
# Example EgressPolicy injecting a Secret Manager API key into Gemini API calls
rules:
  - https:
      hostnames:
        - generativelanguage.googleapis.com
      ports:
        numbers:
          - 443
      effects:
        replaceHeaders:
          - header: x-goog-api-key
            credentialUri: ate-secret://secretmanager.googleapis.com/projects/my-project/secrets/gemini-api-key/versions/latest
```

Inside the agent container, initialize the SDK with a harmless placeholder key (`GEMINI_API_KEY=placeholder`). `atenet-egress` intercepts the TLS stream via the projected MITM CA (`egress-mitm.ate.dev`), swaps `x-goog-api-key` out of band, and forwards the request to `generativelanguage.googleapis.com`. Even if prompt injection executes `env` or reads `/proc/self/environ`, the real key does not exist inside the sandbox.

### Pattern B: Passwordless OIDC Federation With `actorJwt` (AI Gateways and Internal Tools)
For internal MCP servers, enterprise AI gateways (such as GKE Inference Gateway or Envoy AI Gateway), or downstream APIs that need per-agent audit trails:
- Attach an `actorJwt` rule in `EgressPolicy` targeting your gateway hostname.
- The gateway validates the incoming `Authorization: Bearer <jwt>` against `ate-idp-server`'s public JWKS (`/.well-known/openid-configuration`).
- Policy engines inspect `sub: "actor/<atespace>/<actor-name>"` to enforce per-tenant rate limits, token budgets, and audit logs without distributing static API keys to agents.

### Pattern C: Handling Long-Lived Connections Across Suspend/Resume
Because actor hibernation closes active TCP sockets and resume can land on a different worker IP:
- Prefer stateless HTTPS/SSE or Streamable HTTP MCP transport over long-lived stateful TCP sessions.
- Configure database and MCP clients inside actors with short connection idle lifetimes and automatic reconnect-on-EOF retry logic.

## 4. Production Security Hardening Checklist

Before opening a cluster to real tenants, verify every item below:

| Control Area | Workshop Default | Production Action Required |
| :--- | :--- | :--- |
| **Bootstrap Admin** | `system:serviceaccount:ate-system:ate-client` | Override `--ateapi-authz-bootstrap-owners` (`ATE_API_AUTHZ_BOOTSTRAP_OWNERS`) with explicit human OIDC admin principals and restrict RBAC on `serviceaccounts/token` in `ate-system`. |
| **Control Plane Endpoint** | `enable_private_endpoint = false` (public control plane, private nodes) | Enable `master_authorized_networks_config` (allow only VPN/bastion/CI CIDRs) or set `enable_private_endpoint = true` with IAP / VPN access. |
| **Credential Provider RBAC** | ClusterRole reading Secrets across all namespaces | Replace the default ClusterRoleBinding with namespace-scoped `Role` + `RoleBinding` grants limited strictly to dedicated secret namespaces (for example `tenant-alpha-secrets`). |
| **Egress Secret Scope** | Single demo Secret in `workshop-secrets` | Enforce `secretSelector.matchLabels` in `k8s-credential-provider-namespace-policy` so each `Atespace` can resolve only explicitly labeled Secrets, or move to GCP Secret Manager. |
| **JWT Signing Key Rotation** | Initial auto-generated ES256 key | Run zero-downtime key rotation on a fixed schedule using `kubectl ate admin add-jwt-key`, wait for JWKS cache expiry, `activate-jwt-key`, then `remove-jwt-key`. |
| **Supply Chain Integrity** | Digest-pinned `ActorTemplate` images | Enforce Artifact Registry vulnerability scanning and Binary Authorization policies so only signed, attested digests can deploy to `ate-system` and `WorkerPool`s. |
| **Atespace Naming** | Static demo names (`tenant-alpha`, `tenant-beta`) | Never reuse a deleted `Atespace` name (OpenFGA grants are keyed by name). Generate unique tenant identifiers (for example `tenant-acme-01`). |
| **Terraform State** | Local state file | Enable versioned GCS remote state with uniform bucket-level access using [`terraform/backend.tf.example`](../terraform/backend.tf.example). |

## 5. Observability, SLOs, and Alerting

[`terraform/gke.tf`](../terraform/gke.tf) enables Google Cloud Managed Service for Prometheus (`managed_prometheus { enabled = true }`) and GKE system/workload logging.

### Key Production Golden Signals

| Signal | Where to Observe | Suggested Alert Condition |
| :--- | :--- | :--- |
| **Actor Wakeup Latency (p95 / p99)** | `atenet-router` request duration & `ate-api-server` `ResumeActor` RPC histograms | Warn when p95 > `1s` (gVisor) or > `2.5s` (microVM); check GCS region alignment and node disk IOPS. |
| **Request Parking Shedding (`503`)** | `atenet-router` HTTP `503` counter (`no worker has room` / `router at capacity`) | Page when sustained `503` rate > `1%` over 5 minutes; scale `WorkerPool.spec.replicas` or tune `--parked-request-budget`. |
| **Worker Pool Utilization** | `kubectl ate top workers` and `ate-api-server` worker capacity gauges | Autoscale worker replicas when active allocated RAM exceeds `70%` of warm pool limits so bursts stay inside parking budget. |
| **Actor Crash Rate (`ACTOR_STATE_CRASHED`)** | `ate-api-server` lifecycle state transitions | Alert on spikes; inspect `kubectl ate logs actor <name> -a <atespace> --source=lifecycle` for OOM kills or `wakeupProbe` timeouts. |
| **Credential Injection Failures** | `atenet-egress` `ext-proc` logs (`egress denied`) & `k8s-credential-provider` `/statusz` | Alert on `503` (provider unreachable) and spike in `403` (misconfigured policy or unauthorized secret probe). |

If you deploy an OpenTelemetry Collector inside the cluster, remember that actors have default-deny egress: attach an explicit `EgressPolicy` allowing the collector endpoint if agents export traces or metrics directly.

## 6. Cost Engineering and Right-Sizing

1. **Choose the lightest `preferredFidelity` that satisfies your agent:**
   - `SNAPSHOT_FIDELITY_MEMORY`: Largest GCS footprint (process RAM + rootfs + volumes), fastest warm resume (<500ms). Use for interactive coding agents, Jupyter/REPL sessions, and stateful web agents.
   - `SNAPSHOT_FIDELITY_ROOTFS`: Skips RAM dump while preserving installed runtime packages and files. Good for agents that install dependencies once and tolerate cold process startup.
   - `SNAPSHOT_FIDELITY_VOLUMES`: Smallest GCS footprint; checkpoints only `durableDir`. Ideal when all conversation history and workspace artifacts live on `/data/workspace`.
2. **Automate Idle Suspension:**
   Agent Substrate `v1.0.1` suspends actors explicitly via API/CLI (there is no built-in idle auto-evictor yet). Build a lightweight idle-reaper controller in your orchestration layer that tracks last-request timestamps and calls `SuspendActor` after 2 to 5 minutes of inactivity. That keeps your oversubscription ratio high (often 8x to 15x fewer nodes than 1-Pod-per-agent).
3. **Storage Lifecycle Policies on GCS:**
   Set GCS Object Lifecycle rules on temporary/unreferenced prefixes and prune stale `Tag`s regularly so long-lived snapshot storage does not grow unbounded.
4. **Machine Family Selection:**
   - **gVisor workers:** `c3-standard-8` or `c3-standard-16` with `hyperdisk-balanced` for high density and predictable Intel Sapphire Rapids CPU feature sets (never E2).
   - **microVM workers:** `c3-standard-*` or `c4-standard-*` with nested virtualization (`/dev/kvm`), or bare-metal nodes (`c3-standard-176-metal`) at large scale to eliminate nested virtualization overhead.

## Further Reading

- Return to the [Documentation Hub](README.md) for all guides and diagrams.
- Review [05. Production Gotchas and Troubleshooting](05-production-gotchas-and-troubleshooting.md) for day-2 operational runbooks.
