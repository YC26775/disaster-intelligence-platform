# =====================================================================
# Step 6 -- the data lake and source ingestion.
#
# One bucket with two prefixes rather than two buckets: `raw/` holds
# bytes exactly as the agencies served them, `curated/` will hold the
# Parquet the pipeline produces in step 7. Lifecycle rules are
# prefix-scoped, so the two still get different retention without the
# duplication of a second bucket, policy and OAC.
#
# RAW IS IMMUTABLE AND VERSIONED. The whole point of a raw zone is that
# a reprocessing run months later can reproduce an old result byte for
# byte. NOAA actively republishes corrected files for past years -- at
# the time of writing the bulk directory carried TWO different re-issue
# stamps for both 2024 and 2025 -- so "the 2024 file" is not a stable
# thing. Versioning means a correction never destroys the bytes an
# earlier load actually used.
# =====================================================================

resource "aws_s3_bucket" "lake" {
  bucket = "dip-lake-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_public_access_block" "lake" {
  bucket                  = aws_s3_bucket.lake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "lake" {
  bucket = aws_s3_bucket.lake.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_versioning" "lake" {
  bucket = aws_s3_bucket.lake.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_lifecycle_configuration" "lake" {
  bucket     = aws_s3_bucket.lake.id
  depends_on = [aws_s3_bucket_versioning.lake]

  # Raw source files are read by a monthly batch job and otherwise never
  # touched. Standard-IA costs ~45% less per GB and the retrieval fee is
  # irrelevant at one read a month. 30 days is the minimum before a
  # transition is allowed.
  rule {
    id     = "raw-to-infrequent-access"
    status = "Enabled"
    filter { prefix = "raw/" }
    transition {
      days          = 30
      storage_class = "STANDARD_IA"
    }
  }

  # Superseded raw versions exist to make an old load reproducible, not
  # forever. A year covers any realistic "why did last quarter's numbers
  # differ" investigation.
  rule {
    id     = "expire-old-raw-versions"
    status = "Enabled"
    filter { prefix = "raw/" }
    noncurrent_version_expiration { noncurrent_days = 365 }
  }

  # A failed multipart upload leaves parts that are invisible in the
  # console but still billed. The ingest function streams large files as
  # multipart, so this is not hypothetical.
  rule {
    id     = "abort-incomplete-multipart"
    status = "Enabled"
    filter {}
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}

# --- ingest function -------------------------------------------------

# NOT a container image, unlike the API. This function's only
# dependencies are urllib and boto3, both already in the managed
# runtime, so a zip is smaller, faster to cold start and avoids an ECR
# repository entirely. Reach for a container when compiled dependencies
# force it -- the API needs one for psycopg's libpq; this does not.
data "archive_file" "ingest" {
  type        = "zip"
  source_file = "${path.module}/../backend/ingest/handler.py"
  output_path = "${path.module}/.build/ingest.zip"
}

resource "aws_iam_role" "ingest" {
  name = "dip-ingest-exec"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ingest_logs" {
  role       = aws_iam_role.ingest.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# Write-only into raw/, plus the reads needed to decide whether a file
# changed. It cannot touch curated/, cannot delete, and cannot reach any
# other bucket -- an ingest job that goes wrong can waste money but
# cannot destroy a prior load.
data "aws_iam_policy_document" "ingest_s3" {
  statement {
    actions   = ["s3:PutObject", "s3:GetObject", "s3:GetObjectTagging"]
    resources = ["${aws_s3_bucket.lake.arn}/raw/*"]
  }
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.lake.arn]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["raw/*"]
    }
  }
}

resource "aws_iam_role_policy" "ingest_s3" {
  name   = "lake-raw-write"
  role   = aws_iam_role.ingest.id
  policy = data.aws_iam_policy_document.ingest_s3.json
}

resource "aws_cloudwatch_log_group" "ingest" {
  name              = "/aws/lambda/dip-ingest"
  retention_in_days = 14
}

# NOT in the VPC, deliberately -- the mirror image of the API function.
# The API is inside because it must reach RDS and must not reach the
# internet. This one must reach the internet (three government sites)
# and has no reason to touch the database. Putting it in the VPC would
# require a NAT Gateway at ~$32/month purely to let it download files.
resource "aws_lambda_function" "ingest" {
  function_name = "dip-ingest"
  role          = aws_iam_role.ingest.arn
  runtime       = "python3.13"
  architectures = ["arm64"]
  handler       = "handler.handler"

  filename         = data.archive_file.ingest.output_path
  source_code_hash = data.archive_file.ingest.output_base64sha256

  # The 277 MB FEMA file is the long pole. Streaming avoids holding it in
  # memory, but it still has to cross the wire, so the timeout is near
  # Lambda's 15-minute ceiling.
  timeout = 900
  # Lambda allocates network and CPU in proportion to memory. 1024 MB is
  # not for footprint -- the function streams in 8 MB chunks -- it is to
  # get enough bandwidth that large files finish inside the timeout.
  memory_size = 1024

  environment {
    variables = {
      DIP_LAKE_BUCKET = aws_s3_bucket.lake.id
      DIP_RAW_PREFIX  = "raw"
    }
  }

  depends_on = [aws_cloudwatch_log_group.ingest]
}
