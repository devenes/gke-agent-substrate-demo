# 06. Instructor Workshop Guide and Demo Cheat Sheet

Use this runbook to deliver a 3-hour technical workshop or a 45-minute executive live demo using this repository.

## 1. Half-Day Workshop Agenda (3 Hours)

| Time | Module | Docs / Lab | Learning Outcome |
| :--- | :--- | :--- | :--- |
| `00:00 - 00:25` | **1. Why Agent Substrate?** | [`01-concepts-and-architecture.md`](01-concepts-and-architecture.md) | Understand Pod-per-agent limits, Actor vs Worker decoupling, Golden Snapshots, and the 7 Actor states. |
| `00:25 - 00:55` | **2. Component Architecture Breakdown** | [`02-component-analysis.md`](02-component-analysis.md) | Trace every component (`ate-api-server`, `ate-controller`, `atelet`, `ateworker`, `atenet-router`, `atenet-egress`, `k8s-credential-provider`, `ate-idp-server`). |
| `00:55 - 01:15` | **3. GKE 1.37+ Terraform Infrastructure Review** | [`03-infrastructure-and-capacity-math.md`](03-infrastructure-and-capacity-math.md) | Review the 4 isolated node pools, IAM downscoped tokens, `sysctls`, and capacity oversubscription math. |
| `01:15 - 01:25` | **Break** | | |
| `01:25 - 01:55` | **4. Hands-On: State, Fidelity, and Multiplexing** | Labs 1, 2, 3 | Prove RAM + rootfs + volume teleport, compare `MEMORY`/`ROOTFS`/`VOLUMES`, multiplex 12 actors on 2 Pods. |
| `01:55 - 02:20` | **5. Hands-On: Multi-Tenant Pools & Request Parking** | Labs 4, 5 | Share one pool across two binaries and atespaces; saturate a 2-slot pool and observe request parking. |
| `02:20 - 02:45` | **6. Hands-On: Zero-Trust Egress, AuthZ & microVMs** | Labs 6, 7, 8 | Prove zero secrets in sandbox, inject K8s Secrets and Actor JWTs out of band, enforce OpenFGA policies, fork Tags, compare gVisor vs microVM. |
| `02:45 - 03:00` | **7. Production Operations & Q&A** | [`05-production-gotchas-and-troubleshooting.md`](05-production-gotchas-and-troubleshooting.md) | Review gotchas (`auto_upgrade=false`, no E2 workers, SPIFFE allowlists, TCP reconnects, teardown). |

## 2. Pre-Session Instructor Checklist (30 Minutes Before Start)

Run these steps before attendees enter the room so images, Golden Snapshots, and warm workers are already cached:

```bash
# 1. Confirm local CLI tools, GKE cluster credentials, and Layer 2 install
make install-tools
make kubeconfig
make preflight

# 2. Confirm rendered digest-pinned templates and base K8s objects exist
make render-templates
make base-apply
make workerpools-apply

# 3. Optional full rehearsal check across all 8 labs, then reset clean
# make verify-labs
make labs-clean

# 4. Verify live status snapshot
make status
```

## 3. Two-Terminal Live Demo Flow

Split your presenter screen vertically:
- **Left terminal (Control Plane Watch):** Keeps live state visible to the audience.
- **Right terminal (Lab Execution):** Runs `make lab1` through `make lab8` commands.

### Left Terminal Watch Commands

During Labs 1 to 5 (Multiplexing and Parking):
```bash
watch -n 2 'kubectl -n ate-workshop-pools get pods && echo "---" && kubectl ate get workers && echo "---" && kubectl ate get actors -A'
```

During Lab 6 (Zero-Trust Egress):
```bash
kubectl -n ate-system logs -f deployment/atenet-egress -c ext-proc
```

During Lab 8 (gVisor vs microVM):
```bash
watch -n 2 'kubectl ate get workers --sandbox-class microvm && echo "---" && kubectl ate get actors -a tenant-alpha'
```

## 4. High-Impact Talking Points per Lab

- **Lab 1 (Teleport):** Pause after `kubectl ate suspend actor --mode=sync`. Point to the left screen showing `WORKER POD: <none>`. Ask the room: "Where is the agent's RAM right now?" Answer: "Encrypted in GCS, paying zero compute." Then wake it and show `memory_count: 3`.
- **Lab 2 (Fidelity):** Show the 3-row table (`3/3/3` vs `1/3/3` vs `1/1/3`). Emphasize that developers pick the right fidelity per workload without changing application code.
- **Lab 3 (Multiplexing):** Point to the Kubernetes Pod count (`2` Pods) next to the Substrate Actor count (`12` Actors). Explain why Kubernetes `etcd` never sees the actor churn.
- **Lab 4 (Multi-Template):** Emphasize that platform teams operate image-agnostic `WorkerPool`s while application teams ship any OCI image they want via `ActorTemplate`.
- **Lab 5 (Request Parking):** Highlight that `atenet-router` turns momentary burst saturation into a 2-second wait instead of an HTTP 503 failure, while capping memory with `--parked-request-max`.
- **Lab 6 (Zero-Trust Egress):** Call `/env-audit` first to show zero secrets inside the container. Explain that even if prompt injection achieves full shell execution inside the agent, there is no API key or cloud token to steal.
- **Lab 7 (AuthZ, Tags, Upgrades):** Highlight two separate RBAC systems: Kubernetes RBAC protects `WorkerPool`s, while OpenFGA `AccessPolicy` protects tenant `Atespace`s, `Actor`s, and `Tag`s.
- **Lab 8 (gVisor vs microVM):** Point to `/proc/version` changing from gVisor to a real Linux guest kernel while using the exact same container image digest.

## 5. Frequently Asked Workshop Questions

**Q: Can I run Agent Substrate on GKE Autopilot?**
A: No. Agent Substrate requires GKE Standard 1.37+ because worker Pods need specific sandbox capabilities and node-level `atelet` DaemonSets. For GKE Autopilot or GPU passthrough, use Agent Sandbox on GKE instead.

**Q: Why does Terraform create separate `ate-system-infra` and `ate-postgres` node pools?**
A: Security blast-radius isolation and predictable resources. Keeping control plane components and PostgreSQL off worker nodes ensures a sandbox bug on a worker node cannot co-locate with `ate-api-server` or the state database.

**Q: Why does `atelet` have zero IAM permissions on the snapshot bucket?**
A: Defense in depth (Threat Model T-08 and T-36). If a worker node were compromised, it could not list or read other tenants' snapshots. `ate-api-server` mints short-lived, prefix-downscoped tokens for each individual actor transfer via `ate-snapshot-transfer`.

**Q: Do I need to change my agent SDK (ADK, LangChain, Claude Code, MCP) to run on Agent Substrate?**
A: No. Agent Substrate runs standard OCI container images inside gVisor or microVM sandboxes. Any HTTP/gRPC/WebSocket agent or MCP server works without SDK lock-in.

**Q: Can actors run GPU workloads?**
A: Not today. Device/GPU passthrough is currently unsupported in Agent Substrate v1.0.x because GPU memory state cannot easily checkpoint and resume onto arbitrary hardware. Run CPU-based agent runtimes on Agent Substrate and call GPU inference endpoints (such as GKE Inference Gateway or Vertex AI) through `EgressPolicy`.

## Next Step

For production architecture, Cloud SQL HA, zero-downtime worker upgrades, and real Gemini/Vertex AI egress patterns, continue to [07. Advanced Production Patterns](07-advanced-production-patterns.md).
