# =====================================================================
# Terraform state backend.
#
# One S3 bucket. No DynamoDB table -- Terraform 1.10+ locks natively on
# S3 with `use_lockfile = true`, so the old DynamoDB lock table is a
# resource with nothing left to do.
#
#   cd infrastructure/bootstrap
#   terraform init && terraform apply
#
# Run once per AWS account, then never again.
# =====================================================================

data "aws_caller_identity" "current" {}

locals {
  # S3 bucket names are globally unique across ALL AWS accounts, so a
  # plain "dip-tfstate" would collide with any other person who tried the
  # same obvious name. The account id makes it unique without leaking
  # anything -- an account id is not a secret.
  state_bucket = "dip-tfstate-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket" "state" {
  bucket = local.state_bucket

  # State is the only thing in this project that is NOT reproducible from
  # the repo. Everything else can be rebuilt; a destroyed state file means
  # Terraform has forgotten about live resources and will try to create
  # duplicates of them.
  lifecycle {
    prevent_destroy = true
  }
}

# Versioning is the actual disaster recovery here. A corrupted or
# truncated state push is recoverable only if the previous version is
# still there.
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# State plaintext contains database endpoints and, depending on the
# resource, generated secrets. It must never be reachable anonymously.
resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Old state versions accumulate forever otherwise. 90 days is long enough
# to recover from any mistake anyone notices, and keeps the bucket free.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-old-state-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}
