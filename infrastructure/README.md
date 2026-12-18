# Infrastructure — Terraform

The AWS envelope for the platform. `docs/architecture.md` describes the target topology;
this directory is what actually exists in the account.

> **Nothing here is deployed yet beyond the cost guardrails.** That is deliberate — step 1
> proves `terraform apply` works and that spending is alarmed *before* any billable
> resource is written.

## Layout

```
infrastructure/
├── bootstrap/           run ONCE per account. Creates the S3 state bucket.
│                        Uses LOCAL state (it cannot store state in the bucket
│                        it is creating), and that state file IS committed.
├── versions.tf          terraform >= 1.10, aws ~> 6.0, S3 backend (partial)
├── providers.tf         region + default_tags (Project tag drives cost reports)
├── variables.tf         project / region / profile / alert_email / budget
├── budgets.tf           TWO budgets — see "Why two budgets" below
├── main.tf              root stack
└── terraform.tfvars.example
```

## First run

```bash
# 1. state bucket (once per account, local state)
terraform -chdir=bootstrap init
terraform -chdir=bootstrap apply

# 2. point the root stack at that bucket
terraform -chdir=bootstrap output -raw backend_hcl > backend.hcl

# 3. root stack
cp terraform.tfvars.example terraform.tfvars    # then set alert_email
terraform init -backend-config=backend.hcl
terraform apply
```

`terraform apply` printing an `account_id` that matches the account you meant is the
check that this landed where you intended.

## Why two budgets

This account runs on promotional credits, and that breaks the obvious single-budget setup.

A normal cost budget measures **net** spend — what is payable after credits are applied.
While credits last, that number is `$0.00`, so the budget never fires, and the first
warning about overspending would arrive as an invoice *after* the credits ran out.

So there are two, and they answer different questions:

| budget | `include_credit` | measures | fires when |
| :-- | :-- | :-- | :-- |
| `dip-gross-monthly` | `false` | usage as if credits did not exist | burn rate exceeds the monthly ceiling |
| `dip-net-payable` | `true` | what is actually owed | **credits are exhausted** |

The second one is the important one: it is silent for the entire credit period and then
fires the month real money starts. AWS Budgets is free for the first two budgets per
account, which is exactly how many this uses.

## Conventions

- **No access keys in files.** Everything goes through a named CLI profile (`profile` var).
- **Region is `us-east-1`** — cheapest, complete service coverage, and the only region
  that can issue an ACM certificate usable by CloudFront.
- `.terraform.lock.hcl` **is committed**; `*.tfvars` and `backend.hcl` are not.
