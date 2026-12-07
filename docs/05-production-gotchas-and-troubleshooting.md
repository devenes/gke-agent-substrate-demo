# 05. Production Gotchas and Troubleshooting

This runbook collects the most common failure modes operators hit when running Agent Substrate v1.0.1 on GKE, along with fast diagnostic commands and fixes.

## 1. Quick Diagnostic Commands

Run these first whenever a lab or workload behaves unexpectedly:

```bash
# Cluster nodes, versions, and KVM capacity
kubectl get nodes -o wide
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.capacity.ate\.dev/kvm}{"\n"}{end}'

# Control plane health
kubectl -n ate-system get pods,svc,networkpolicy
kubectl -n ate-system logs deployment/ate-api-server --tail=100
kubectl -n ate-system logs deployment/atenet-router -c atenet-router --tail=100
kubectl -n ate-system logs deployment/atenet-egress -c ext-proc --tail=100

# WorkerPools, Workers, and Actors
kubectl get workerpools -A
kubectl get sandboxconfigs
kubectl ate get workers
kubectl ate get actors -A
```

## 2. Common Failure Modes and Fixes

### 2.1 Actor Stuck in `ACTOR_STATE_CRASHED`

**Symptom:** `kubectl ate resume actor` fails with `FAILED_PRECONDITION`, and `kubectl ate get actor` shows `ACTOR_STATE_CRASHED`.

**Common causes:**
1. A worker Pod was deleted (GKE node auto-upgrade, Spot VM preemption, or manual node drain) and the actor did not suspend inside the 30-minute grace window.
2. The actor exceeded its `resources.limits.memoryBytes` and hit cgroup OOM kill.
3. The container `wakeupProbe` failed to return HTTP 200 within `timeoutSeconds`.

**Fix:**
- If the actor has a previous durable snapshot in GCS, revert it back to `ACTOR_STATE_SUSPENDED`, then resume:
  ```bash
  kubectl ate revert actor <name> -a <atespace>
  kubectl ate resume actor <name> -a <atespace>
  ```
- Inspect lifecycle events to find the root cause:
  ```bash
  kubectl ate logs actor <name> -a <atespace> --source=lifecycle
  ```
- Prevention: Keep `auto_upgrade = false` and on-demand (never Spot) VMs on all worker node pools, as configured in [`terraform/gke.tf`](../terraform/gke.tf).

### 2.2 Ingress Router Refuses Direct Requests or `kubectl port-forward`

**Symptom:** Sending `curl` directly to `atenet-router` fails at TLS handshake or returns unauthorized.

**Cause:** `atenet-router` only accepts mTLS clients presenting a `PodCertificate` whose SPIFFE ID is listed in `--ingress-allowed-spiffe-ids`. Plain `curl` or `kubectl port-forward` directly to Envoy does not carry an allowed client certificate.

**Fix:**
- From a developer workstation, always use `kubectl ate proxy actor <actor> <local>:<remote> -a <atespace>`. Make sure `spiffe://cluster.local/ns/ate-system/sa/atenet-client` is in `--ingress-allowed-spiffe-ids`.
- From an in-cluster application pod, mount `podCertificate` and `clusterTrustBundle` projected volumes (see [`manifests/k8s/base/router-client.yaml`](../manifests/k8s/base/router-client.yaml)) and include `spiffe://cluster.local/ns/<ns>/sa/<sa>` in `--ingress-allowed-spiffe-ids`.
- Note: Redeploying `atenet` replaces the allowlist completely. Always pass the full comma-separated list.

### 2.3 In-Cluster Pod Times Out Reaching `api.ate-system.svc:443`

**Symptom:** A pod running `kubectl ate --endpoint=api.ate-system.svc:443` or a gRPC client hangs until timeout with no error body.

**Cause:** Substrate installs a Kubernetes `NetworkPolicy` in `ate-system` that drops traffic to `ate-api-server` from any namespace without the label `ate.dev/api-access=true` (and always blocks worker pods).

**Fix:**
```bash
kubectl label namespace <client-namespace> ate.dev/api-access=true
```

### 2.4 `ActorTemplate` Creation Rejected: Missing Image Digest

**Symptom:** `kubectl ate create actor-template` fails validation complaining about the container image field.

**Cause:** Agent Substrate requires immutable digest-pinned references (`<registry>/<repo>/<image>@sha256:...`). Floating tags like `:v1.0.0` or `:latest` are rejected at admission.

**Fix:** Run `make build-images && make render-templates`, which writes exact `@sha256:` digests into `.env.images` and verifies every template before rendering.

### 2.5 Outbound HTTPS Fails With TLS Unknown Authority or HTTP 403

**Symptom:** In Lab 6, `POST /egress/fetch` fails with `x509: certificate signed by unknown authority` or returns HTTP `403`.

**Causes and Fixes:**
- **TLS unknown authority:** The actor's `ActorTemplate` did not mount the `egress-mitm.ate.dev` `trustBundle` or did not set `SSL_CERT_DIR=/run/ate/egress-trust-bundle`. Check [`stateful-agent-memory.yaml`](../manifests/substrate/templates/stateful-agent-memory.yaml).
- **HTTP 403 on `credentialUri`:** `k8s-credential-provider` starts with an empty default-deny namespace policy and loads `/etc/k8s-credential-provider/namespace-policy.yaml` **once at startup** in `v1.0.1` (it does not hot-reload ConfigMap edits). After applying [`credential-provider-namespace-policy.yaml`](../manifests/k8s/policies/credential-provider-namespace-policy.yaml), restart the Deployment:
  ```bash
  kubectl -n ate-system rollout restart deployment/k8s-credential-provider
  kubectl -n ate-system rollout status deployment/k8s-credential-provider --timeout=60s
  ```
  You can also inspect live grants on port `4040`:
  ```bash
  kubectl -n ate-system port-forward deployment/k8s-credential-provider 4040:4040
  curl -s 'http://127.0.0.1:4040/statusz?format=json' | jq '{policy_grant_details, policy_error}'
  ```
- **Delay after creating or changing an `EgressPolicy` on a running actor:** The sandbox DNS relay takes up to 5 seconds to observe a newly attached policy, and `atenet-egress` caches egress policy lookups for `--egress-policy-cache-ttl` (default `10s`). Also note that `kubectl ate update egress-policy` enforces optimistic concurrency (`metadata.uid` and `metadata.version` preconditions from `get egress-policy -o yaml`); for static manifests, delete and recreate the policy or inject those metadata fields first.
- **HTTP 403 on loopback/metadata IP:** Expected hardening in v1.0.1. `atenet-egress` blocks loopback, link-local, and cloud metadata IPs (`169.254.169.254`) even if a hostname resolves to them.
- **Check exact denial reason:**
  ```bash
  kubectl -n ate-system logs deployment/atenet-egress -c ext-proc | grep 'egress denied'
  ```

### 2.6 MicroVM Worker Pods Stay `Pending` Forever

**Symptom:** `workshop-microvm` WorkerPool shows `0/2` ready and pods stay `Pending`.

**Causes and Fixes:**
1. **No `/dev/kvm` nodes:** Nested virtualization can only be enabled when creating a GKE node pool (`enable_nested_virtualization = true`), and E2 VMs do not support it. Verify `ate.dev/kvm` capacity on nodes.
2. **Wrong node pool taint:** `ate-controller` automatically adds only one toleration to microVM workers: `ate.dev/sandboxClass=microvm:NoSchedule`. If you taint the pool with another key, add a matching toleration in `WorkerPool.spec.template.tolerations`.
3. **Missing `microvm` `SandboxConfig`:** Re-run `SANDBOX_CLASSES=gvisor,microvm make substrate-install` so `ate-setup` stages the five microVM assets to `gs://<bucket>-assets` and applies `SandboxConfig/microvm`.

### 2.7 `atelet` Fails Snapshot Upload With 403

**Symptom:** `kubectl ate suspend actor --mode=sync` fails with storage permission errors.

**Cause:** Either `ate-api-server` lacks `roles/iam.serviceAccountTokenCreator` on `ate-snapshot-transfer`, or `ate-snapshot-transfer` lacks `roles/storage.objectAdmin` / `roles/storage.bucketViewer` on the snapshot bucket, or `SNAPSHOT_TRANSFER_GSA_NAME` passed to `ate-setup` does not match the Terraform GSA name.

**Fix:** Compare `terraform -chdir=terraform output` against the `ate-api-server` deployment environment variables and verify [`terraform/iam.tf`](../terraform/iam.tf) applied cleanly. Never grant `atelet` broad roles on the snapshot bucket as a workaround.

### 2.8 TCP Connections (Databases and MCP Servers) Drop Across Suspend/Resume

**Symptom:** Long-lived outbound TCP connections to external databases or remote MCP servers break after an actor suspends and resumes.

**Cause:** When an actor suspends, its `atunnel` egress tunnel closes and its worker IP changes on resume. External servers cannot keep an idle TCP socket open across hibernation and node teleportation.

**Fix:** Design agent tools and MCP clients to reconnect cleanly on EOF or connection reset, or use stateless HTTP/HTTPS tool calls with retry logic.

### 2.9 Do Not Reuse Deleted Atespace Names

**Rule:** OpenFGA grants in `ate-api-server` are keyed by atespace name. If you delete an atespace and immediately create a new one with the exact same name, in-flight requests authorized for the old atespace could land on the new one. In production, always create fresh unique tenant atespace names (for example `tenant-acme-01`, `tenant-acme-02`).

### 2.10 Replace Default Bootstrap Owner Before Production

**Rule:** `ate-setup` defaults `ATE_API_AUTHZ_BOOTSTRAP_OWNERS` to `system:serviceaccount:ate-system:ate-client` so demos work out of the box. In any shared or production cluster, override `ATE_API_AUTHZ_BOOTSTRAP_OWNERS` with explicit human admin identities (OIDC `sub` claims) and restrict RBAC on `serviceaccounts/token` in `ate-system`.

### 2.11 Bundled PostgreSQL PVC Fails With `Quota 'SSD_TOTAL_GB' exceeded`

**Symptom:** `make substrate-install` times out waiting for `statefulset/postgres`, and `kubectl -n ate-system describe pvc data-postgres-0` shows `QUOTA_EXCEEDED: Quota 'SSD_TOTAL_GB' exceeded. Limit: 500.0`.

**Cause:** Bundled PostgreSQL requests a `500Gi` PVC. On GKE's default `standard-rwo` (`pd-balanced`) StorageClass, `500Gi` plus `pd-balanced` node boot disks exceeds the default `500 GB` regional `SSD_TOTAL_GB` quota on standard GCP projects.

**Fix:** [`scripts/install-substrate.sh`](../scripts/install-substrate.sh) defaults `--ateapi-postgres-storage-class=standard` (`pd-standard`, backed by `DISKS_TOTAL_GB`). If an earlier failed install left a pending claim on `standard-rwo`, delete `statefulset/postgres` and `pvc/data-postgres-0` in `ate-system`, then re-run `make substrate-install`.

## 3. Observability and Managed Prometheus Checks

[`terraform/gke.tf`](../terraform/gke.tf) enables Google Cloud Managed Service for Prometheus (`managed_prometheus { enabled = true }`). Combine CLI live views with Cloud Monitoring metrics when diagnosing capacity or latency spikes:

```bash
# Live per-worker CPU and memory consumption across pools
kubectl ate top workers

# Inspect active parked requests and resume latency logs in atenet-router
kubectl -n ate-system logs deployment/atenet-router -c atenet-router --tail=100

# Verify k8s-credential-provider live namespace policy grants and Secret cache
kubectl -n ate-system port-forward deployment/k8s-credential-provider 4040:4040
curl -s 'http://127.0.0.1:4040/statusz?format=json' | jq .

# Check PodCertificate and ClusterTrustBundle issuance health
kubectl get clustertrustbundles
kubectl get podcertificaterequests -A
```
