# =====================================================================
# Database credentials.
#
# The password is GENERATED, never typed and never committed. It exists
# in exactly two places: Secrets Manager (what the API reads) and
# Terraform state (encrypted, in a bucket with every public-access block
# on). It is never in the repo and never in a shell history.
#
# Secrets Manager costs $0.40/month. Parameter Store SecureString would
# be free and would work -- Secrets Manager is chosen because rotation
# and cross-service resource policies are built in, and because the
# Lambda in step 4 reads it with one API call.
# =====================================================================

resource "random_password" "db" {
  length = 32

  # RDS rejects '/', '@', '"' and spaces in a master password. Listing
  # the allowed set explicitly is safer than excluding and hoping.
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "db" {
  name        = "${var.project}/db/master"
  description = "Master credentials for the ${var.project} serving database."

  # Default is 30 days, during which the NAME cannot be reused. On a
  # project that may be torn down and rebuilt repeatedly, that turns a
  # destroy+apply cycle into an error. 0 = delete immediately.
  recovery_window_in_days = 0
}

# The shape is the one RDS itself uses, so the same JSON works whether it
# is read by hand, by the API, or by RDS-managed rotation later.
resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    engine   = "postgres"
    host     = aws_db_instance.main.address
    port     = aws_db_instance.main.port
    dbname   = var.db_name
    username = var.db_username
    password = random_password.db.result
  })
}
