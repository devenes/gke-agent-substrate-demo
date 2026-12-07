# Security Policy

## Supported Versions

Security fixes and dependency updates target the latest release on the `master` branch (currently aligned with **Agent Substrate v1.0.1** and **GKE Standard 1.37+**).

## Reporting a Vulnerability

Please **do not** open public GitHub issues for suspected security vulnerabilities.

Instead, report vulnerabilities privately through GitHub Security Advisories:
- https://github.com/devenes/gke-agent-substrate-workshop/security/advisories/new

Include a clear description of the issue, reproduction steps, affected files or manifests, and any suggested remediation. You will receive an acknowledgement as quickly as possible.

## Important Workshop vs Production Notes

This repository is designed as a hands-on educational workshop and reference demo:

1. **Intentional demo placeholder secret:** [`manifests/k8s/base/workshop-secrets.yaml`](manifests/k8s/base/workshop-secrets.yaml) contains a non-sensitive static string (`workshop-demo-injected-secret-token`) used solely to verify out-of-band header injection against `httpbin.org` in Lab 6. It is not a real credential.
2. **Bootstrap admin owner:** By default, upstream `ate-setup` grants bootstrap owner access to `system:serviceaccount:ate-system:ate-client` so workshop CLI demos work without extra IdP wiring. In any shared or production cluster, override `ATE_API_AUTHZ_BOOTSTRAP_OWNERS` with explicit human OIDC principals.
3. **Production hardening:** Review the complete security checklist in [`docs/07-advanced-production-patterns.md`](docs/07-advanced-production-patterns.md) (private GKE endpoints, namespace-scoped Secret RBAC, JWT signing key rotation, and Cloud SQL IAM auth) before deploying to production.

For vulnerabilities in Agent Substrate itself, please follow the upstream security policy at [agent-substrate/substrate](https://github.com/agent-substrate/substrate).
