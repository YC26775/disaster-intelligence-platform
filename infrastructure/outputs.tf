output "account_id" {
  description = "The account everything lands in. Printed so a wrong-account apply is obvious."
  value       = data.aws_caller_identity.current.account_id
}

output "region" {
  value = var.region
}

# --- database ---------------------------------------------------------
# The endpoint is not a secret; the password is, and it is never output.
# Read credentials with:
#   aws secretsmanager get-secret-value --secret-id dip/db/master \
#     --profile dip --query SecretString --output text
# Reads the pointer, not an instance resource, so it follows a promotion
# instead of naming whichever instance was built first.
output "db_endpoint" {
  description = "Hostname of the instance currently serving the API."
  value       = nonsensitive(data.aws_ssm_parameter.db_host.value)
}

output "db_secret_name" {
  description = "Secrets Manager entry holding the master credentials."
  value       = aws_secretsmanager_secret.db.name
}

# --- api --------------------------------------------------------------
output "api_url" {
  description = "Base URL of the read API."
  value       = aws_apigatewayv2_api.api.api_endpoint
}

output "ecr_repository_url" {
  description = "Push the Lambda image here."
  value       = aws_ecr_repository.api.repository_url
}

output "site_url" {
  description = "The public site. Serves both the frontend and, under /api, the API."
  value       = "https://${aws_cloudfront_distribution.web.domain_name}"
}

output "web_bucket" {
  description = "S3 bucket holding the built frontend."
  value       = aws_s3_bucket.web.id
}

output "distribution_id" {
  description = "Needed to invalidate the cache after a deploy."
  value       = aws_cloudfront_distribution.web.id
}

output "dashboard_url" {
  description = "CloudWatch dashboard for the whole stack."
  value       = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.main.dashboard_name}"
}
