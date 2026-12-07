## Summary

<!-- Briefly describe what changed and why. -->

## Type of Change

- [ ] Bug fix
- [ ] New feature or workshop lab
- [ ] Documentation update
- [ ] Infrastructure / CI improvement

## Verification Checklist

- [ ] `make test` passes locally (`go test -race -cover`, `go vet`)
- [ ] `make lint` passes locally (Terraform fmt/validate, Kustomize, yamllint, ShellCheck, docs style)
- [ ] No secrets, tokens, or personal GCP project IDs included in diffs or PR description
- [ ] Matching documentation in `docs/` updated if behavior changed
