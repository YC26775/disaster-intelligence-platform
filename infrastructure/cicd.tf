# =====================================================================
# CI/CD identity -- GitHub Actions assuming AWS roles via OIDC.
#
# No access keys. GitHub mints a short-lived OIDC token per job, AWS
# trades it for ~1 hour of credentials, and nothing long-lived exists to
# leak. An IAM user with keys in repository secrets would be the usual
# shortcut and the usual way a project like this gets compromised.
#
# TWO ROLES, because the two things CI does have very different blast
# radii:
#
#   plan   -- read-only, assumable from any ref, so pull requests can
#             run `terraform plan` and show what a merge would change.
#   deploy -- narrow write, assumable ONLY from refs/heads/main, and
#             only able to push images, update the API's code, write the
#             web bucket and invalidate the CDN.
#
# What is deliberately NOT here: a role that can run `terraform apply`.
# Applying this stack means writing IAM, RDS and Secrets Manager, which
# is admin in all but name. Infrastructure changes stay a deliberate
# local apply where a person reads the plan; CI only ever deploys code.
# =====================================================================

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]

  # AWS stopped validating these for this provider in 2023 -- it uses its
  # own trust store now -- but the API still requires the field, and a
  # provider created without it cannot be imported cleanly later.
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fcd",
  ]
}

# aud pins the audience so a token minted for some other service cannot
# be replayed here; sub pins WHICH repository and ref may assume it.
data "aws_iam_policy_document" "gha_assume_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Any ref of this one repository: a pull request's token carries
    # "pull_request", not a branch, so a branch-pinned condition here
    # would stop PRs from planning at all.
    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:*"]
    }
  }
}

data "aws_iam_policy_document" "gha_assume_deploy" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Exactly main. Not "repo:owner/name:*" -- that would let any branch
    # or any pull request deploy, which is the whole thing this is for.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:ref:refs/heads/main"]
    }
  }
}

# --- plan role --------------------------------------------------------
resource "aws_iam_role" "gha_plan" {
  name               = "${var.project}-gha-plan"
  description        = "GitHub Actions: read-only, for terraform plan on pull requests."
  assume_role_policy = data.aws_iam_policy_document.gha_assume_plan.json
}

resource "aws_iam_role_policy_attachment" "gha_plan_readonly" {
  role       = aws_iam_role.gha_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# ReadOnlyAccess covers everything a refresh reads EXCEPT the secret's
# value, which aws_secretsmanager_secret_version refreshes by calling
# GetSecretValue. Without it `plan` fails outright.
#
# This is a real exposure and worth naming: anyone who can change a
# workflow in this repository can print the database password. That is
# the repository owner and nobody else -- it is private, and GitHub does
# not issue OIDC tokens to pull requests from forks -- and the same
# password already sits in the API's Lambda configuration and in
# Terraform state. The alternative, planning with -refresh=false, hides
# exactly the drift a plan is there to catch.
data "aws_iam_policy_document" "gha_plan_extra" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.db.arn]
  }
}

resource "aws_iam_role_policy" "gha_plan_extra" {
  name   = "read-db-secret"
  role   = aws_iam_role.gha_plan.id
  policy = data.aws_iam_policy_document.gha_plan_extra.json
}

# --- deploy role ------------------------------------------------------
resource "aws_iam_role" "gha_deploy" {
  name               = "${var.project}-gha-deploy"
  description        = "GitHub Actions: push images, update the API, publish the frontend."
  assume_role_policy = data.aws_iam_policy_document.gha_assume_deploy.json
}

data "aws_iam_policy_document" "gha_deploy" {
  # The login token is account-wide by definition -- there is no
  # repository-scoped form of it. What the token can then DO is bounded
  # by the next statement.
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    resources = [
      aws_ecr_repository.api.arn,
      aws_ecr_repository.pipeline.arn,
    ]
  }

  # UpdateFunctionCode, not UpdateFunctionConfiguration: the environment
  # holds the database host and password, and promotion rewrites it. A
  # deploy has no business touching that, and this role cannot.
  statement {
    actions = [
      "lambda:UpdateFunctionCode",
      "lambda:GetFunction",
      "lambda:GetFunctionConfiguration",
    ]
    resources = [aws_lambda_function.api.arn]
  }

  # No DeleteObject. deploy-web.sh does not use `aws s3 sync --delete`,
  # because a visitor who loaded the old index.html a second ago still
  # needs the old chunks; a role that cannot delete makes that permanent.
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.web.arn]
  }

  statement {
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.web.arn}/*"]
  }

  statement {
    actions   = ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation"]
    resources = [aws_cloudfront_distribution.web.arn]
  }
}

resource "aws_iam_role_policy" "gha_deploy" {
  name   = "deploy-code"
  role   = aws_iam_role.gha_deploy.id
  policy = data.aws_iam_policy_document.gha_deploy.json
}

# --- what the workflows need to know ----------------------------------
# Printed rather than hardcoded in the workflow files: the account id is
# in both role ARNs, and a workflow with the wrong account fails in a
# confusing way at assume time.
output "gha_plan_role_arn" {
  description = "Set as the AWS_PLAN_ROLE repository variable in GitHub."
  value       = aws_iam_role.gha_plan.arn
}

output "gha_deploy_role_arn" {
  description = "Set as the AWS_DEPLOY_ROLE repository variable in GitHub."
  value       = aws_iam_role.gha_deploy.arn
}

output "tfstate_bucket" {
  description = "Set as the TFSTATE_BUCKET repository variable in GitHub."
  value       = "${var.project}-tfstate-${data.aws_caller_identity.current.account_id}"
}
