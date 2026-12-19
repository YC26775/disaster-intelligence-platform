# =====================================================================
# Read API — FastAPI on Lambda, behind an API Gateway HTTP API.
#
# NETWORKING, and why the function is INSIDE the VPC.
# A Lambda outside the VPC has no fixed egress address, so the database's
# security group would have to allow 0.0.0.0/0 on 5432 -- a Postgres port
# open to the internet, which is scanned continuously. Putting the
# function in the VPC lets the DB rule reference the function's SECURITY
# GROUP instead, so the API is the only thing besides the operator's
# laptop that can reach the database.
#
# The usual objection to a VPC Lambda is cost: it loses internet access,
# so reaching AWS APIs needs a NAT Gateway (~$32/mo) or interface
# endpoints (~$7.20/mo each). Neither is needed HERE because this
# function talks to exactly one thing -- RDS, inside the VPC. The
# credentials it would otherwise fetch from Secrets Manager are injected
# as environment variables at deploy time instead. See locals.db_env.
# =====================================================================

# --- image registry ---------------------------------------------------
resource "aws_ecr_repository" "api" {
  name                 = "${var.project}-api"
  image_tag_mutability = "MUTABLE"

  # Catches a vulnerable base image without running anything on a
  # schedule. Basic scanning is free.
  image_scanning_configuration {
    scan_on_push = true
  }
}

# Without this, every deploy leaves another ~400 MB image behind at
# $0.10/GB-month forever. Three is enough to roll back to.
resource "aws_ecr_lifecycle_policy" "api" {
  repository = aws_ecr_repository.api.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 3 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 3 }
      action       = { type = "expire" }
    }]
  })
}

# --- execution role ---------------------------------------------------
data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "api" {
  name               = "${var.project}-api-exec"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume.json
}

# The VPC-access managed policy grants the ENI create/describe/delete
# calls Lambda itself makes to attach the function to the VPC. It does
# NOT grant the function any network permission -- that is the security
# group's job. It also carries the CloudWatch Logs permissions, so no
# separate basic-execution policy is needed.
resource "aws_iam_role_policy_attachment" "api_vpc" {
  role       = aws_iam_role.api.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# --- the function's own security group --------------------------------
resource "aws_security_group" "lambda" {
  name        = "${var.project}-lambda"
  description = "Read API function. Reaches the database and nothing else."
  vpc_id      = data.aws_vpc.default.id
}

# The only egress rule. A function that can reach exactly one port on one
# security group cannot exfiltrate anywhere, and makes the "no NAT
# needed" claim structural rather than a happy accident.
resource "aws_vpc_security_group_egress_rule" "lambda_to_db" {
  security_group_id            = aws_security_group.lambda.id
  description                  = "Postgres to the serving database"
  referenced_security_group_id = aws_security_group.db.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

# The matching ingress on the database side. Referencing a security group
# rather than a CIDR is the whole point: the function has no stable IP.
resource "aws_vpc_security_group_ingress_rule" "db_from_lambda" {
  security_group_id            = aws_security_group.db.id
  description                  = "Postgres from the read API function"
  referenced_security_group_id = aws_security_group.lambda.id
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
}

# --- the function -----------------------------------------------------
locals {
  # Injected at DEPLOY time, read from the Secrets Manager entry that
  # remains the source of truth. A VPC Lambda with no NAT cannot call the
  # Secrets Manager API at request time, and an interface endpoint to let
  # it costs ~$7.20/mo -- half the database. The trade is that the
  # password is in the function's configuration (encrypted at rest with
  # the default Lambda KMS key) rather than fetched per invocation.
  #
  # The hardening path, not taken yet: RDS IAM authentication. The token
  # is signed locally with SigV4, so it needs no network call and no
  # endpoint, and no password would exist anywhere.
  db_env = {
    # Not aws_db_instance.main.address: see aws_ssm_parameter.db_host.
    # Updating this variable is also what ENDS a promotion -- a Lambda
    # configuration update drains the warm execution environments, so
    # nothing keeps a pooled connection open to the old instance.
    DIP_DB_HOST     = nonsensitive(data.aws_ssm_parameter.db_host.value)
    DIP_DB_PORT     = tostring(var.db_port)
    DIP_DB_NAME     = var.db_name
    DIP_DB_USER     = var.db_username
    DIP_DB_PASSWORD = random_password.db.result

    # One request per container in Lambda, so a large pool buys nothing
    # and just holds connections open against a t4g.micro's modest
    # max_connections.
    # A Lambda execution environment serves exactly ONE invocation at a
    # time, and no handler issues concurrent queries, so a second pooled
    # connection can never be in use -- it would only sit idle holding a
    # slot on a database that allows 79 of them. Pool size is therefore
    # the real connection control here, not the concurrency quota:
    # worst case is now (concurrency x 1) rather than (concurrency x 2),
    # and it stays correct if the quota is ever raised.
    DIP_POOL_MIN = "1"
    DIP_POOL_MAX = "1"

    # Verify the certificate, not merely use one. libpq defaults to
    # "prefer", which encrypts and then trusts whatever it is handed;
    # the bundle is baked into the image by backend/Dockerfile. This
    # works only because DIP_DB_HOST is the real RDS endpoint rather
    # than a CNAME -- see the note on aws_ssm_parameter.db_host, which
    # chose that deliberately to keep this door open.
    DIP_DB_SSLMODE     = "verify-full"
    DIP_DB_SSLROOTCERT = "/opt/rds-ca.pem"

    # A query that hangs also holds one of 79 connections for as long as
    # it hangs. On 2026-12-18 requests ran to API Gateway's 30s ceiling.
    DIP_STATEMENT_TIMEOUT_MS = "15000"
  }
}

resource "aws_lambda_function" "api" {
  function_name = "${var.project}-api"
  role          = aws_iam_role.api.arn

  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.api.repository_url}:${var.api_image_tag}"
  architectures = ["arm64"]

  # Deploys go through lambda:UpdateFunctionCode in CI, not through
  # Terraform, so the live image is something the PIPELINE of deploys
  # decides -- the same split as aws_ssm_parameter.db_host and the
  # serving host. Without this, every plan after a deploy would show a
  # diff and the next apply would roll the API back to whatever
  # api_image_tag happened to say.
  #
  # The variable still seeds the function on first create, and still
  # names a real tag, so a from-scratch apply brings up working code.
  lifecycle {
    ignore_changes = [image_uri]
  }

  # NO reserved_concurrent_executions, and not by choice: this account's
  # TOTAL Lambda concurrency quota is 10 (new accounts get far less than
  # the usual 1000), and AWS refuses any reservation that leaves fewer
  # than 10 unreserved. There is nothing left to reserve.
  #
  # That quota is currently the only thing bounding database connections:
  # 10 environments x DIP_POOL_MAX. If the quota is ever raised, that
  # protection silently disappears -- see the DIP_POOL_MAX note below for
  # why the real fix lives there instead.

  # 512 MB is not about memory -- Lambda scales CPU with it, and the
  # import of fastapi + psycopg dominates cold start. Below ~512 the init
  # gets slow enough to be the main latency a first visitor sees.
  memory_size = 512

  # The API's own target is p95 < 500ms. 30s is a ceiling for the
  # pathological case, not an expectation; API Gateway caps at 29s anyway.
  timeout = 30

  environment {
    variables = local.db_env
  }

  vpc_config {
    subnet_ids         = data.aws_subnets.default.ids
    security_group_ids = [aws_security_group.lambda.id]
  }

  depends_on = [aws_iam_role_policy_attachment.api_vpc]
}

# Explicit, so the retention is 14 days rather than "forever". Left
# implicit, Lambda creates this group itself with no expiry and the logs
# bill grows without limit.
resource "aws_cloudwatch_log_group" "api" {
  name              = "/aws/lambda/${var.project}-api"
  retention_in_days = 14
}

# --- HTTP front door --------------------------------------------------
# HTTP API, not REST API: ~70% cheaper, lower latency, and none of the
# REST-only features (request validation, API keys, WAF) are used here.
resource "aws_apigatewayv2_api" "api" {
  name          = "${var.project}-api"
  protocol_type = "HTTP"

  # Allows the API to be called directly during development. Once
  # CloudFront serves /api/* from the same origin as the frontend
  # (step 5) there is no cross-origin request left to permit, and this
  # can be narrowed to nothing.
  cors_configuration {
    allow_origins = var.api_cors_origins
    allow_methods = ["GET"]
    allow_headers = ["content-type"]
    max_age       = 300
  }
}

resource "aws_apigatewayv2_integration" "api" {
  api_id                 = aws_apigatewayv2_api.api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api.invoke_arn
  payload_format_version = "2.0"
}

# One catch-all route. The Lambdalith owns its own routing -- FastAPI
# already has a router per resource, and duplicating that table in API
# Gateway would mean every new endpoint needs an infrastructure change.
resource "aws_apigatewayv2_route" "proxy" {
  api_id    = aws_apigatewayv2_api.api.id
  route_key = "ANY /{proxy+}"
  target    = "integrations/${aws_apigatewayv2_integration.api.id}"
}

# `ANY /{proxy+}` does not match the root path, so GET / would 404
# without this.
resource "aws_apigatewayv2_route" "root" {
  api_id    = aws_apigatewayv2_api.api.id
  route_key = "ANY /"
  target    = "integrations/${aws_apigatewayv2_integration.api.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.api.id
  name        = "$default"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.apigw.arn
    format = jsonencode({
      requestId = "$context.requestId"
      method    = "$context.httpMethod"
      path      = "$context.path"
      status    = "$context.status"
      latencyMs = "$context.responseLatency"
      intError  = "$context.integrationErrorMessage"
    })
  }

  # Protects the Lambda bill and the database from a scraper. At
  # portfolio traffic this is never reached; without it, one loop hitting
  # /events is unbounded spend.
  default_route_settings {
    throttling_rate_limit  = 20
    throttling_burst_limit = 40
  }
}

resource "aws_cloudwatch_log_group" "apigw" {
  name              = "/aws/apigateway/${var.project}-api"
  retention_in_days = 14
}

# Without this, API Gateway's invoke is denied and every request 500s.
# source_arn is scoped to this API so no other API can invoke the
# function.
resource "aws_lambda_permission" "apigw" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.api.execution_arn}/*/*"
}
