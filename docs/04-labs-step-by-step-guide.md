# 04. Hands-On Labs Step-by-Step Guide

This guide walks through all 8 workshop labs. Each lab builds on the previous concept and maps to both a single `make` target and manual commands so participants can run them step by step.

## Prerequisites Before Lab 1

Complete Layer 1 (Terraform) and Layer 2 (Agent Substrate + demo images) once before starting the labs:

```bash
# 1. Layer 1: Provision GKE Standard 1.37+, GCS buckets, Artifact Registry, and IAM
cp terraform/terraform.tfvars.example terraform/terraform.tfvars
# Edit terraform/terraform.tfvars with your GCP project_id
make infra-init
make infra-up
make kubeconfig

# 2. Layer 2: Install Agent Substrate v1.0.1 control plane onto GKE
make substrate-install

# 3. Build demo images (records exact @sha256 digests into .env.images)
make build-images
make render-templates

# 4. Deploy workshop namespaces, demo secrets, identities, and router-client pod
make base-apply

# 5. Confirm all environment checks pass
make preflight
```

---

## Lab 1: Full-State Persistence and Sub-Second Actor Teleport

**Goal:** Prove that an actor keeps its in-memory state (RAM), root filesystem files, and `durableDir` workspace across suspend and resume cycles while receiving live `systemInfo.actorMetadata`.

**Quick run:** `make lab1` (script: [`scripts/lab1-state-teleport.sh`](../scripts/lab1-state-teleport.sh))

### Step-by-Step Walkthrough

1. Apply the gVisor `WorkerPool` CRD and verify two warm worker Pods register:
   ```bash
   kubectl apply -f manifests/k8s/workerpools/pool-gvisor.yaml
   kubectl get workerpool -n ate-workshop-pools
   kubectl ate get workers -l workload=workshop-gvisor
   ```
2. Create the `tenant-alpha` atespace and the `stateful-agent-memory` template (note the Golden Snapshot creation):
   ```bash
   kubectl ate create atespace tenant-alpha
   kubectl ate create actor-template -f manifests/substrate/rendered/stateful-agent-memory.yaml
   kubectl ate get actor-templates -a tenant-alpha
   ```
3. Create an actor. It starts in `ACTOR_STATE_SUSPENDED` pointing at the Golden Snapshot and uses zero CPU:
   ```bash
   kubectl ate create actor lab1-agent -a tenant-alpha --template stateful-agent-memory
   kubectl ate get actor lab1-agent -a tenant-alpha
   ```
4. Open a local mTLS tunnel via `kubectl ate proxy actor` (Terminal 1) and send two requests (Terminal 2):
   ```bash
   # Terminal 1
   kubectl ate proxy actor lab1-agent 18081:80 -a tenant-alpha

   # Terminal 2
   curl -sS -X POST -d '{"note":"before-suspend-1"}' http://127.0.0.1:18081/step | jq .
   curl -sS -X POST -d '{"note":"before-suspend-2"}' http://127.0.0.1:18081/step | jq .
   ```
   Observe that `memory_count`, `rootfs_count`, and `volume_count` all reach `2`, and `actor.name` equals `lab1-agent` (read live from `/run/ate/actor-name`).
5. Suspend the actor synchronously so its memory, rootfs, and durable volume upload to GCS:
   ```bash
   kubectl ate suspend actor lab1-agent -a tenant-alpha --mode=sync
   kubectl ate get actor lab1-agent -a tenant-alpha
   ```
   Notice `WORKER POD` becomes `<none>` and `VERSION` increments.
6. Send a 3rd request through the proxy. `atenet-router` wakes the actor on demand onto any ready worker in `workshop-gvisor`:
   ```bash
   curl -sS -X POST -d '{"note":"after-resume-3"}' http://127.0.0.1:18081/step | jq .
   ```
   **Expected result:** `memory_count: 3`, `rootfs_count: 3`, `volume_count: 3`, and `memory_notes` still contains all three notes!

### Teaching Point

Notice that `kubectl ate logs actor lab1-agent -a tenant-alpha -f` follows logs across worker pod transitions. Even if the actor teleports to the other worker Pod after suspend, its RAM and disk state match the exact millisecond it paused.

---

## Lab 2: Snapshot Fidelity Modes (`MEMORY` vs `ROOTFS` vs `VOLUMES`)

**Goal:** Compare how the three `preferredFidelity` modes trade snapshot size against warm-resume state preservation.

**Quick run:** `make lab2` (script: [`scripts/lab2-snapshot-fidelities.sh`](../scripts/lab2-snapshot-fidelities.sh))

### What Happens

The script registers three `ActorTemplate` definitions using the exact same `stateful-agent` container image:

- `stateful-agent-memory`: `preferredFidelity: SNAPSHOT_FIDELITY_MEMORY`
- `stateful-agent-rootfs`: `preferredFidelity: SNAPSHOT_FIDELITY_ROOTFS`
- `stateful-agent-volumes`: `preferredFidelity: SNAPSHOT_FIDELITY_VOLUMES`

For each template, the script creates an actor, sends 2 `POST /step` calls, suspends with `--mode=sync`, wakes the actor with a 3rd `POST /step` call, and prints all three counters:

| Actor | Fidelity | `memory_count` after resume | `rootfs_count` after resume | `volume_count` after resume |
| :--- | :--- | :---: | :---: | :---: |
| `lab2-memory` | `SNAPSHOT_FIDELITY_MEMORY` | **3** (RAM restored) | **3** (rootfs restored) | **3** (`durableDir` restored) |
| `lab2-rootfs` | `SNAPSHOT_FIDELITY_ROOTFS` | **1** (cold process boot) | **3** (rootfs restored) | **3** (`durableDir` restored) |
| `lab2-volumes` | `SNAPSHOT_FIDELITY_VOLUMES` | **1** (cold process boot) | **1** (clean image layer) | **3** (`durableDir` restored) |

### Teaching Point

Use `MEMORY` when sub-second warm resume and live process state matter (interactive coding agents, Jupyter kernels). Use `VOLUMES` when agents keep all important work on `durableDir` and you want tiny snapshots and clean restarts.

---

## Lab 3: High-Density Multiplexing and Oversubscription

**Goal:** Multiplex 12 stateful actors across just 2 warm worker Pods (6 active slots total) in two waves without creating or deleting a single Kubernetes Pod, then prove Wave 1 actors retain their RAM state when re-awakened.

**Quick run:** `make lab3` (script: [`scripts/lab3-density-multiplex.sh`](../scripts/lab3-density-multiplex.sh))

### Step-by-Step Walkthrough

1. Create 12 actors (`lab3-agent-01` through `lab3-agent-12`) in `tenant-alpha`:
   ```bash
   for i in $(seq -w 1 12); do
     kubectl ate create actor "lab3-agent-${i}" -a tenant-alpha --template stateful-agent-memory
   done
   ```
   Check `kubectl -n ate-workshop-pools get pods`: still only **2** worker Pods exist, and all 12 actors start `SUSPENDED` consuming zero CPU.
2. **Wave 1 (actors `01` to `06`):** Run the in-cluster mTLS `router-client` pod to wake and invoke the first 6 actors across the 2 warm worker Pods, then suspend them to free capacity:
   ```bash
   CLIENT_POD=$(kubectl -n ate-workshop-client get pods -l app=router-client -o jsonpath='{.items[0].metadata.name}')
   kubectl -n ate-workshop-client exec "${CLIENT_POD}" -- \
     router-client --mode=multiplex --atespace=tenant-alpha \
       --actors="lab3-agent-01,lab3-agent-02,lab3-agent-03,lab3-agent-04,lab3-agent-05,lab3-agent-06" \
       --path=/step --body='{"note":"lab3-wave-1"}'
   kubectl ate get workers -l workload=workshop-gvisor
   for i in $(seq -w 1 6); do
     kubectl ate suspend actor "lab3-agent-${i}" -a tenant-alpha --mode=sync
   done
   ```
3. **Wave 2 (actors `07` to `12`):** Wake the next 6 actors onto the exact same 2 worker Pods, inspect utilization with `kubectl ate top workers`, and suspend them:
   ```bash
   kubectl -n ate-workshop-client exec "${CLIENT_POD}" -- \
     router-client --mode=multiplex --atespace=tenant-alpha \
       --actors="lab3-agent-07,lab3-agent-08,lab3-agent-09,lab3-agent-10,lab3-agent-11,lab3-agent-12" \
       --path=/step --body='{"note":"lab3-wave-2"}'
   for i in $(seq -w 7 12); do
     kubectl ate suspend actor "lab3-agent-${i}" -a tenant-alpha --mode=sync
   done
   ```
4. **Wave 3 (re-wake verification):** Re-invoke actors `01` to `06` and verify every actor returns `memory_count: 2` while the Kubernetes Pod count in `ate-workshop-pools` stayed fixed at 2.

### Teaching Point

In standard Kubernetes, 12 stateful agents mean 12 Pods, 12 scheduling cycles, and 12 PVCs. On Agent Substrate, Kubernetes sees 2 steady Pods while `ate-api-server` multiplexes dozens or hundreds of actors across them through fast suspend and restore cycles.

---

## Lab 4: Multi-Template Shared WorkerPool and Cross-Atespace Isolation

**Goal:** Show that a `WorkerPool` is image-agnostic compute capacity shared safely across different binaries and tenant `Atespace`s.

**Quick run:** `make lab4` (script: [`scripts/lab4-multi-template.sh`](../scripts/lab4-multi-template.sh))

### Architecture

```mermaid
flowchart LR
    T1["Atespace: tenant-alpha\nTemplate: stateful-agent-shared\n(Go Stateful Agent image)"] -->|"workerSelector: workload=workshop-shared"| WP["WorkerPool: workshop-shared\n(2 warm ateworker-gvisor Pods)"]
    T2["Atespace: tenant-beta\nTemplate: tool-runner-shared\n(Go Tool Runner image)"] -->|"workerSelector: workload=workshop-shared"| WP
```

### Verification Steps

1. Apply [`manifests/k8s/workerpools/pool-shared.yaml`](../manifests/k8s/workerpools/pool-shared.yaml).
2. Create `tenant-alpha/stateful-agent-shared` (`stateful-agent` image) and `tenant-beta/tool-runner-shared` (`tool-runner` image).
3. Wake one actor from each atespace and call `/step` on `lab4-alpha-agent` and `/run` (`word_count`) on `lab4-beta-tools`.
4. Confirm with `kubectl ate get workers -l workload=workshop-shared` that both workloads run inside isolated gVisor sandboxes on the same warm pool, and that each response prints its own `actor.atespace` from `/run/ate/atespace`.

---

## Lab 5: Request Parking Under Pool Saturation

**Goal:** Prove that `atenet-router` parks inbound requests during short capacity bursts and serves them once a worker frees up instead of returning immediate HTTP `503` errors.

**Quick run:** `make lab5` (script: [`scripts/lab5-request-parking.sh`](../scripts/lab5-request-parking.sh))

### Setup

- `workshop-parking` has `replicas: 2` with `limits: {cpu: "1", memory: 1Gi}`.
- `stateful-agent-parking` requests `limits: {cpuMillicores: 1000, memoryBytes: 536870912}`.
- Therefore, only **2** actors can run at the same time in `workshop-parking`.

### Experiment

1. Wake `lab5-park-01` and `lab5-park-02`. Both worker slots are now 100% full (`1000/1000` millicores each).
2. Send two concurrent requests to `lab5-park-03` and `lab5-park-04`.
   - `ate-api-server` returns `ResourceExhausted: no worker has room for the actor`.
   - Instead of returning `503` right away, `atenet-router` admits both requests into its **parking lot** and retries with backoff.
3. One second later (inside the default `5s` park budget), suspend `lab5-park-01` and `lab5-park-02` in parallel so both worker slots free up before the budget expires.
4. **Expected result:** `router-client` reports `HTTP 200` for both `lab5-park-03` and `lab5-park-04` with latencies around 2.5 to 3.5 seconds (parking wait + sub-second restore).
5. **Bonus test:** Repeat step 2 without suspending `lab5-park-01` and `lab5-park-02`. After 5 seconds, `atenet-router` cleanly returns `HTTP 503` with `no worker has room for the actor`.

---

## Lab 6: Zero-Trust Egress and Out-of-Band Credential Injection

**Goal:** Prove that untrusted agent sandboxes hold zero secrets, start with default-deny outbound networking, and receive injected API keys or per-actor signed JWTs outside the sandbox.

**Quick run:** `make lab6` (script: [`scripts/lab6-zero-trust-egress.sh`](../scripts/lab6-zero-trust-egress.sh))

```mermaid
sequenceDiagram
    autonumber
    participant Actor as lab6-egress-agent (Zero Secrets)
    participant Egress as atenet-egress (MITM Gateway)
    participant CredProv as k8s-credential-provider
    participant API as ate-api-server
    participant Origin as https://httpbin.org/headers

    Actor->>Egress: HTTPS GET (Authorization: placeholder)
    alt Step 2: No EgressPolicy
        Egress-->>Actor: Connection refused (default-deny)
    else Step 4: Secret Injection Policy
        Egress->>CredProv: Resolve ate-secret://k8s.io/default/workshop-secrets/demo-api-key/token
        CredProv-->>Egress: workshop-demo-injected-secret-token
        Egress->>Origin: Authorization: Bearer workshop-demo-injected-secret-token
        Origin-->>Actor: Echoes injected Authorization header
    else Step 5: Actor JWT Policy
        Egress->>API: MintActorJwt(tenant-alpha/lab6-egress-agent)
        API-->>Egress: Signed ES256 JWT (sub: actor/tenant-alpha/lab6-egress-agent)
        Egress->>Origin: Authorization: Bearer <signed-jwt>
        Origin-->>Actor: Echoes signed actor JWT
    end
```

### Five Verification Steps

1. **Zero-secret audit:** Call `GET /env-audit`. Confirm `zero_secrets_verified: true` and `SSL_CERT_DIR: /run/ate/egress-trust-bundle`.
2. **Default-deny proof:** Call `POST /egress/fetch` targeting `https://httpbin.org/headers` with no `EgressPolicy`. The call fails because all outbound traffic is blocked by default.
3. **Allowlist only:** Apply [`manifests/substrate/policies/egress-allow-https.yaml`](../manifests/substrate/policies/egress-allow-https.yaml). Repeat the fetch: succeeds with `status_code: 200` and lists the loaded MITM trust bundle CA.
4. **Kubernetes Secret injection:**
   - Apply [`manifests/k8s/policies/credential-provider-namespace-policy.yaml`](../manifests/k8s/policies/credential-provider-namespace-policy.yaml) so `k8s-credential-provider` allows `tenant-alpha` to read `workshop-secrets`, and restart `deployment/k8s-credential-provider` (`v1.0.1` loads the policy file once at startup).
   - Replace the egress policy with [`manifests/substrate/policies/egress-secret-injection.yaml`](../manifests/substrate/policies/egress-secret-injection.yaml).
   - Send `{"url":"https://httpbin.org/headers","headers":{"Authorization":"placeholder"}}` (retrying across the 5s DNS relay and 10s `--egress-policy-cache-ttl` propagation window).
   - Confirm `httpbin.org` received `Bearer workshop-demo-injected-secret-token` while the actor only ever saw `placeholder`.
5. **Per-actor JWT injection:**
   - Replace the policy with [`manifests/substrate/policies/egress-actor-jwt.yaml`](../manifests/substrate/policies/egress-actor-jwt.yaml).
   - Repeat the same request with `Authorization: placeholder`.
   - The script decodes the echoed JWT payload automatically and verifies `sub: "actor/tenant-alpha/lab6-egress-agent"` and `aud: ["https://httpbin.org"]`.
   - Tip: If `httpbin.org` is slow or unreachable during a live workshop, override the target host with `EGRESS_TEST_HOST=postman-echo.com EGRESS_TEST_URL=https://postman-echo.com/headers make lab6` (or point to your own HTTPS header-echo endpoint).

---

## Lab 7: OpenFGA Authorization, Snapshot Tags, and Immutable Upgrades

**Goal:** Enforce multi-tenant API authorization with OpenFGA `AccessPolicy`, fork actors from named snapshot `Tag`s, and upgrade a suspended actor to a new `ActorTemplate` without losing workspace files.

**Quick run:** `make lab7` (script: [`scripts/lab7-authz-tags-upgrade.sh`](../scripts/lab7-authz-tags-upgrade.sh))

### Key Steps

1. **Per-atespace OpenFGA `AccessPolicy`:**
   - Apply [`access-policy-tenant-alpha.yaml`](../manifests/substrate/policies/access-policy-tenant-alpha.yaml) (`tenant-alpha-editor` = `editor`, `tenant-alpha-viewer` = `viewer`).
   - Apply [`access-policy-tenant-beta.yaml`](../manifests/substrate/policies/access-policy-tenant-beta.yaml) (`tenant-beta-editor` = `editor`).
   - Mint short-lived Kubernetes tokens (`--audience=api.ate-system.svc`) and pass `--token-file` to `kubectl ate`:
     - `tenant-alpha-viewer` can list actors in `tenant-alpha`, but gets `PermissionDenied` on `create actor`.
     - `tenant-alpha-editor` gets `PermissionDenied` when trying to read `tenant-beta`.
2. **Durable Snapshot `Tag` and Forking:**
   - Write state to `lab7-origin`, suspend synchronously, and tag its snapshot:
     ```bash
     kubectl ate create tag lab7-golden-v1 -a tenant-alpha --actor lab7-origin --scope published
     ```
   - Create a brand-new actor `lab7-fork` directly from `--tag lab7-golden-v1`.
   - Call `GET /state` on `lab7-fork`: it starts with `lab7-origin`'s exact checkpointed memory and files, while `/run/ate/actor-name` dynamically shows `lab7-fork`.
3. **Immutable Template Upgrade (`v1` -> `v2`):**
   - Point suspended `lab7-origin` at `stateful-agent-v2`:
     ```bash
     kubectl ate update actor lab7-origin -a tenant-alpha --template stateful-agent-v2
     ```
   - Wake `lab7-origin`: `/env-audit` shows `AGENT_ROLE: workshop-v2-upgraded`, and `/state` confirms `volume_count` and `volume_notes` survived the upgrade cleanly!

---

## Lab 8: Sandbox Class Comparison (`gVisor` vs `Cloud Hypervisor microVM`)

**Goal:** Run the exact same `stateful-agent` image on both `gvisor` and `microvm` `WorkerPool`s and observe the real isolation and runtime differences.

**Quick run:** `make lab8` (script: [`scripts/lab8-gvisor-vs-microvm.sh`](../scripts/lab8-gvisor-vs-microvm.sh))

### Verification Steps

1. Confirm `atelet` detected `/dev/kvm` on `ate-workers-microvm`:
   ```bash
   kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.capacity.ate\.dev/kvm}{"\n"}{end}'
   ```
2. Apply [`manifests/k8s/workerpools/pool-microvm.yaml`](../manifests/k8s/workerpools/pool-microvm.yaml) and create `stateful-agent-microvm`.
3. Compare `GET /healthz` (`kernel_version`) between `lab8-gvisor` and `lab8-microvm`:
   - `lab8-gvisor` reports gVisor's userspace Sentry Linux ABI string (for example `Linux version 4.19.0-gvisor ...`).
   - `lab8-microvm` reports the dedicated Linux guest kernel running inside Cloud Hypervisor (for example `Linux version 6.18.56 ...`).
4. Call `POST /step` on `lab8-microvm`, suspend with `--mode=sync`, wake it, and call `POST /step` again. Confirm `memory_count: 2` and `volume_count: 2` prove full Cloud Hypervisor guest RAM + `virtio-fs` persistence!

---

## Cleanup Between Sessions

Run all 8 labs sequentially to validate a fresh cluster end to end:

```bash
make verify-labs
```

Remove all lab actors, tags, policies, templates, and `WorkerPool`s while keeping the GKE cluster and Agent Substrate control plane ready:

```bash
make labs-clean
```

To tear down everything when the workshop finishes:

```bash
make substrate-uninstall
make infra-down
```
