# dcode-registry-login

Logs a GitHub Actions job (GitHub-hosted or CodeBuild-hosted runner) into `registry.dcode.tech`
and writes the token to `~/.terraform.d/credentials.tfrc.json`, so every later `terraform init`
in the job can download private modules. Terraform itself is not installed here: pair it with
`hashicorp/setup-terraform`.

## IAM login (recommended, no secrets)

```yaml
- uses: hashicorp/setup-terraform@v3
  with: { terraform_wrapper: false }

- uses: we-dcode/github-actions/dcode-registry-login@main
  with:
    role-arn: arn:aws:iam::767398028162:role/terraform-internal-registry-<customer>
```

Requirements on the customer side:

* the job runs with an AWS identity (CodeBuild service role, or `aws-actions/configure-aws-credentials`);
* that role is allowed `sts:AssumeRole` on the `role-arn` above;
* Dcode has created that role with a trust policy naming the customer's role, and registered it.

Leave `role-arn` empty to log in as the job's own role (only for roles Dcode registered directly).

## Username / password login (static credentials, kept for the transition)

```yaml
- uses: we-dcode/github-actions/dcode-registry-login@main
  with:
    username: ${{ secrets.TERRAFORM_REGISTRY_USERNAME }}
    password: ${{ secrets.TERRAFORM_REGISTRY_PASSWORD }}
```

Unchanged behaviour of the original action.

## Inputs

| input | default | notes |
|---|---|---|
| `role-arn` | `''` | selects IAM login |
| `registry` | `registry.dcode.tech` | |
| `username`, `password` | `''` | together select Dex login |

Outputs: `method` (`iam` / `dex`), `tenant` (IAM only).

`registry-login.sh` is the same client script as in `gitea-devops/registry-auth/client/`; it needs
`aws`, `python3` and `jq`, all present on GitHub-hosted runners and CodeBuild standard images.
