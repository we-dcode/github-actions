# GitHub actions

Reusable actions for CI that uses the Dcode Terraform registry (`registry.dcode.tech`).

## `dcode-registry-login`

Logs a job into the registry with an AWS IAM role and exports `TF_TOKEN_registry_dcode_tech` for every later step in that job. No registry password.

```yaml
- uses: hashicorp/setup-terraform@v3
  with:
    terraform_wrapper: false

- uses: we-dcode/github-actions/dcode-registry-login@v2
  with:
    role-arn: arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>
```

The job must already be running with AWS credentials that can assume `role-arn`. On a CodeBuild runner that is the project service role. On a GitHub-hosted runner, call `aws-actions/configure-aws-credentials` first.

### Username / password (v1 only)

Username/password login was removed in v2. To keep using it, pin `@v1`:

```yaml
- uses: we-dcode/github-actions/dcode-registry-login@v1
  with:
    username: ${{ secrets.DCODE_REGISTRY_USERNAME }}
    password: ${{ secrets.DCODE_REGISTRY_PASSWORD }}
```

Passing `username` or `password` to `@v2` fails with a pointer to `@v1`.

### How the login works

The role in account `767398028162` has no AWS permissions. It exists so STS can name the caller. `registry-auth` trusts only that name.

1. The job calls `sts:AssumeRole` on `arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>`.
2. The action signs an STS `GetCallerIdentity` request with those temporary credentials. The signature covers the header `X-Registry-Audience: registry.dcode.tech`, so the proof cannot be reused against another service.
3. The action POSTs that signed request to `https://registry.dcode.tech/v1/iam/login`. The registry forwards it to STS and reads the assumed-role ARN from the STS response. It does not see the secret key.
4. That ARN must be listed on exactly one tenant in `registry-auth`. The registry returns a token valid for 1 hour, scoped to that tenant's module namespaces.
5. The action exports `TF_TOKEN_registry_dcode_tech` and writes `~/.terraform.d/credentials.tfrc.json`. `terraform init` sends the token as `Authorization: Bearer`. The registry allows the download only when the module namespace is in the tenant's list.

A role that is not in the tenant map gets `403 role_not_registered`. A CI role that cannot assume the Dcode role fails at `sts:AssumeRole` with `AccessDenied`.

## Setup

Do these in order. Cura9 is the working example: Dcode role `terraform-internal-registry-cura9`, trusted caller `arn:aws:iam::910900235959:role/codebuild-terraform-runner-aws-ops`, tenant `cura9`.

### 1. Dcode creates the customer role

In account `767398028162`, create one role per customer. Trust only that customer's CI role. Attach no policies.

`finoptic-infra/gitops/registry-access.tf`:

```hcl
locals {
  registry_customers = {
    cura9 = {
      trusted_role_arns = [
        "arn:aws:iam::910900235959:role/codebuild-terraform-runner-aws-ops",
      ]
    }
  }
}
```

The module names the role `terraform-internal-registry-<customer>`. After apply, the trust policy principal is the customer's CI role, and `list-attached-role-policies` is empty.

### 2. Dcode registers the role on the registry

Add the role ARN from step 1 to the customer tenant in `gitea-devops/helm/charts/registry-auth/values-prod.yaml`, then sync the `registry-auth` app.

```yaml
cura9:
  roles:
    - arn:aws:iam::767398028162:role/terraform-internal-registry-cura9
  namespaces: ["autopilot-for-devops/*"]
```

Rules the process enforces at startup:

* the role account must be in `sts.allowed_accounts` (today only `767398028162`);
* one role ARN belongs to one tenant;
* `namespaces` is required. `autopilot-for-devops/*` is the shared module namespace. `*` allows every namespace.

A role that is not listed here can still assume itself. Login then returns `403 role_not_registered`.

### 3. The customer allows its CI role to assume the Dcode role

On the role from step 1's trust policy (the CodeBuild service role, or the role `configure-aws-credentials` assumes), allow `sts:AssumeRole` on the Dcode role only.

Cura9 does this on `codebuild-terraform-runner-aws-ops` in `ops/il-central-1/cicd/terraform_runner.tf`:

```hcl
{
  Sid      = "AssumeDcodeRegistryLoginRole"
  Effect   = "Allow"
  Action   = ["sts:AssumeRole"]
  Resource = ["arn:aws:iam::767398028162:role/terraform-internal-registry-cura9"]
}
```

Apply that change before the workflow runs. Without it, `aws sts assume-role` returns `AccessDenied`.

### 4. Call the action from the workflow

Install Terraform in the same job, then log in. `terraform_wrapper: false` keeps later `terraform` commands as the real binary.

```yaml
permissions:
  contents: read

jobs:
  plan:
    runs-on: codebuild-terraform-runner-<customer>-${{ github.run_id }}-${{ github.run_attempt }}
    steps:
      - uses: actions/checkout@v4

      - uses: hashicorp/setup-terraform@v3
        with:
          terraform_version: "1.9.8"
          terraform_wrapper: false

      - uses: we-dcode/github-actions/dcode-registry-login@v2
        with:
          role-arn: arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>

      - run: terraform init -input=false
```

On a GitHub-hosted runner, assume the customer CI role before the login step:

```yaml
- uses: aws-actions/configure-aws-credentials@v4
  with:
    role-to-assume: arn:aws:iam::<customer-account>:role/<ci-role>
    aws-region: us-east-1
```

That CI role is the principal trusted in step 1, and it needs the policy from step 3.

### 5. Confirm a run

The login step logs:

```text
registry-login: assuming arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>
registry-login: ok: tenant <customer> expires_in 3600 s
registry token for tenant <customer> (expires in 3600s) exported as TF_TOKEN_registry_dcode_tech
```

`terraform init` then downloads modules under the namespaces from step 2. On the cluster:

```bash
kubectl -n default logs deploy/registry-auth | jq -c 'select(.event=="login")'
```

A successful line has `"result":"ok"`, the customer tenant, and the role ARN from step 1.

## Inputs

| input | default | |
|---|---|---|
| `role-arn` | required | Dcode role from step 1. |
| `registry` | `registry.dcode.tech` | Host written into `TF_TOKEN_<host>`. |
| `username` / `password` | — | Rejected in v2 (use `@v1`). |

Output: `tenant`.

The action needs `aws`, `python3`, and `jq`. GitHub-hosted runners and CodeBuild standard images already have them.

STS GetCallerIdentity is always signed against `sts.us-east-1.amazonaws.com` (not the runner region).
