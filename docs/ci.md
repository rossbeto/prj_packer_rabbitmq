# CI: validation on every PR, bakes by hand through OIDC

Two workflows, with deliberately different powers:

| Workflow | Trigger | Credentials | Does |
|---|---|---|---|
| `.github/workflows/validate.yml` | every pull request, push to `main` | **none** (no `id-token`) | exactly `make ci` |
| `.github/workflows/build-ami.yml` | **`workflow_dispatch` only** | GitHub OIDC → the build role, only in the `ami-build` environment | `packer build`, then `scripts/verify-ami.sh`, and uploads the evidence |

`tests/policy/test_workflows.py` enforces this split: the triggers, the permissions, the environment, SHA-pinned actions, `persist-credentials: false`, and no `${{ }}` inside `run:`.

## One-time setup (a human, with admin rights on the account and the repository)

### 1. The role: `infra/github-oidc` (UNVERIFIED U-04)
```bash
cd infra/github-oidc
cp terraform.tfvars.example terraform.tfvars    # region, github_repository = "<owner>/<repo>"
terraform init
terraform plan -out plan.bin                    # read it: one provider, one role, one inline policy
terraform apply plan.bin
terraform output build_role_arn
```
- `create_provider = false` if the account already has the `token.actions.githubusercontent.com` provider (there can be only one per account).
- `kms_key_arn` only if the bake uses a customer-managed key (`kms_key_id`). That key's **key policy** must also allow the role.
- `session_manager = true` only for `ssh_interface = "session_manager"`. It adds Packer's temporary `packer-*` role and instance profile and `iam:PassRole` to EC2.
- State is local by default. For a team, add a backend before the first apply.

What the role may do (`main.tf`, tested by `terraform test` with a mocked provider):
- **Trust:**
  - `aud = sts.amazonaws.com` and `sub = repo:<owner>/<repo>:environment:ami-build`;
  - `StringEquals` only, no wildcard.
- **EC2:**
  - `Describe*`;
  - launch only with the tag `Project=<project>`;
  - stop, terminate and modify only instances carrying that tag;
  - Packer's temporary key pair and security group;
  - create, tag, deprecate and deregister images and snapshots.
- **Region:** everything is limited to the one region, by an explicit Deny on `aws:RequestedRegion`.
- **Nothing else.** No S3 and no Secrets Manager: the definitions secret is read by the *instance* at first boot, never by the bake.

### 2. The repository
| Setting | Value |
|---|---|
| Environment `ami-build` | **Required reviewers**: every bake waits for an approval. Deployment branches: `main` only. |
| Variable `AWS_BUILD_ROLE_ARN` | `terraform output build_role_arn` |
| Variable `AWS_REGION` | the same region as `common.pkrvars.hcl` |
| Branch protection on `main` | require the `Validate / make ci` check |

These are **variables, not secrets**. A role ARN is not a credential: only a token whose claims match the trust policy can use it.

### 3. Prove the trust (UNVERIFIED U-V09)
1. Run *Build AMI* with the defaults: `mode=test`, `skip-create=true`. It runs the whole bake and every check, and registers no AMI.
2. Temporarily remove `environment: ami-build` from the job on a branch, and run it again. It must fail at *AWS credentials (OIDC)* with `Not authorized to perform sts:AssumeRoleWithWebIdentity`.
3. The `sub` claim of newer repositories may differ (see "Claims" below). If step 1 fails with the same error, decode the token's claims and adjust the trust.

## Running a bake
*Actions → Build AMI → Run workflow*:
- `mode=test` gives a `test-` image (`dev.pkrvars.hcl`, short deprecation).
- `mode=release` uses `release.pkrvars.hcl`. `scripts/check-release-vars.sh` refuses a release from a dirty or placeholder state.
- `skip-create=false` registers the AMI. The workflow then verifies it from the outside and prints its id in the job summary.

The run uploads the `evidence` artifact (90 days), even when the bake fails: the Packer manifest, the Lynis report, the package list, the versions and the systemd exposure scores.

Never cancel a running bake. Killing Packer skips its cleanup, which leaves the builder instance, its security group and its key pair behind. The concurrency group does not cancel; a bake is bounded by the job's 60-minute timeout. If one was killed anyway, find what is left by its tags (`Project=<project>`, `Name=<ami name>-builder`).

## Claims and trust alternatives
GitHub's default `sub` for a job in an environment is `repo:<owner>/<repo>:environment:<name>`. Alternatives, from the strongest:

| Trust on | Condition | Trade-off |
|---|---|---|
| environment (**used**) | `sub = repo:o/r:environment:ami-build` | Reviewers and branch rules on the environment gate every bake |
| environment + workflow file | set a custom sub template on the repository (`include_claim_keys: ["repo", "context", "job_workflow_ref"]`), then match that whole string | Also pins *which* workflow may bake; a rename needs a trust update |
| immutable ids | template with `repository_owner_id` and `repository_id` | Survives a rename or a transfer of the repository; less readable |
| branch | `sub = repo:o/r:ref:refs/heads/main` | No approval step; any workflow on `main` could assume the role |

Never use `StringLike` with `repo:o/r:*`: it accepts pull requests (`repo:o/r:pull_request`) and every branch.

### GitLab CI (the same role shape, another issuer)
```hcl
resource "aws_iam_openid_connect_provider" "gitlab" {
  url            = "https://gitlab.com"   # or your instance's URL
  client_id_list = ["https://gitlab.com"] # = the job's id_tokens aud
}
# trust conditions:
#   gitlab.com:aud = https://gitlab.com
#   gitlab.com:sub = project_path:<group>/<project>:ref_type:branch:ref:main
# and a protected environment / protected branch as the approval gate.
```
```yaml
bake:
  id_tokens:
    AWS_TOKEN: { aud: https://gitlab.com }
  script:
    - >
      aws sts assume-role-with-web-identity --role-arn "$AWS_BUILD_ROLE_ARN"
      --role-session-name "packer-$CI_JOB_ID" --web-identity-token "$AWS_TOKEN"
  when: manual
```

### Any other OIDC issuer (Jenkins, Buildkite, a self-hosted IdP)
The pattern stays the same:
1. Register the issuer URL as an `aws_iam_openid_connect_provider`, with the audience the issuer puts in `aud`.
2. Trust exactly one `sub`, with `StringEquals`, plus `aud`.
3. Keep the same inline policy.

If the issuer cannot issue tokens, the fallback is a short-lived `aws sts assume-role` from a human's own session (`make bake-dev`). Never a long-lived access key in CI.

## Local equivalents
| CI step | Local |
|---|---|
| `make ci` | `make ci` (Docker for the pinned images; `uv sync` first) |
| actionlint + zizmor | `make lint-actions` |
| Terraform fmt / validate / test (mocked) | `make lint-terraform` |
| trivy on `infra/` | `make scan-iac` |
| a bake | `make bake-dev`, a human with their own credentials (L3) |
