# dcode-registry-login

Logs a GitHub Actions job into `registry.dcode.tech` with an IAM role and exports `TF_TOKEN_registry_dcode_tech` for later `terraform init` steps. Terraform is not installed here. Install it with `hashicorp/setup-terraform` in the same job.

Setup for a new customer (Dcode role, tenant map, CI `sts:AssumeRole`, workflow) is in the [repository README](../README.md).

```yaml
- uses: hashicorp/setup-terraform@v3
  with:
    terraform_wrapper: false

- uses: we-dcode/github-actions/dcode-registry-login@v2
  with:
    role-arn: arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>
```

The job must already have AWS credentials that can `sts:AssumeRole` that role. CodeBuild uses the project service role. A GitHub-hosted runner needs `aws-actions/configure-aws-credentials` first.

## Inputs

| input | default | notes |
|---|---|---|
| `role-arn` | required | `arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>` |
| `registry` | `registry.dcode.tech` | |

Output: `tenant`.

Username/password login was removed in v2. To keep using it, pin `@v1`.

`registry-login.sh` is the same client as `gitea-devops/registry-auth/client/registry-login.sh`. It needs `aws`, `python3`, and `jq`.
