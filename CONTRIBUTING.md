# Contributing to GKE Agent Substrate Workshop & Demo Platform

Thank you for contributing to this repository. Whether you are improving documentation, adding new labs, hardening Terraform, or updating demo applications, please follow these guidelines.

## Architectural Principles

1. **Preserve the strict two-layer separation:**
   - [`terraform/`](terraform/) owns Layer 1 GCP infrastructure only (`hashicorp/google` and `hashicorp/google-beta`). Do not add `kubernetes`, `helm`, or `kubectl` providers into Terraform state.
   - [`manifests/`](manifests/), [`scripts/`](scripts/), and [`Makefile`](Makefile) own Layer 2 Agent Substrate installation and workshop workloads.
2. **Never commit secrets or personal GCP identifiers:**
   - Keep `terraform/terraform.tfvars`, `*.tfstate`, `.env.images`, `*.token`, and `manifests/substrate/rendered/` out of version control (all are listed in [`.gitignore`](.gitignore)).
   - Never hardcode real GCP project IDs, account emails, or API keys in manifests, scripts, docs, or PR descriptions.
3. **Keep Go demo apps dependency-free:**
   - All three applications in [`apps/`](apps/) use only the Go standard library (`go.mod` has zero external runtime dependencies) so builds stay fast and easy to audit.

## Local Validation Before Opening a PR

Run the full local validation suite before pushing:

```bash
# 1. Go unit tests with race detector, coverage, and go vet
make test

# 2. Terraform fmt/validate, Kustomize, yamllint, bash -n, ShellCheck, and docs style
make lint
```

### Documentation Style Rules

[`scripts/check-docs-style.py`](scripts/check-docs-style.py) runs automatically in CI across Markdown, Terraform, YAML, shell scripts, and Go comments:
- Avoid Unicode em dashes and en dashes (use ASCII hyphens, colons, or parentheses).
- Keep prose direct, technical, and grounded in verified behavior.
- Ensure every relative Markdown link resolves to an existing file in the repository.

## Pull Request Workflow

1. Create a focused feature or fix branch from `master`.
2. Add or update unit tests for any Go changes in [`apps/`](apps/).
3. Update matching documentation in [`docs/`](docs/) when changing lab behavior, flags, or Terraform variables.
4. Open a Pull Request using the repository PR template and verify all GitHub Actions CI checks pass.

## License

By contributing to this repository, you agree that your contributions will be licensed under the [Apache License 2.0](LICENSE).
