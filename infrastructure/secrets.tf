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

# Close to the shape RDS itself uses, minus "host".
#
# Host is deliberately absent rather than wrong. The serving instance
# changes on every promotion, and the only two ways to keep a host field
# here are to rewrite this secret on each one -- leaving `plan` dirty
# until someone applies -- or to let it quietly rot into a pointer to a
# deleted machine. Nothing reads it either way: the API gets its host
# from /dip/db/serving-host, and the pipeline reads this secret for
# ":password::" alone. /dip/db/serving-host is the answer to "which
# instance", and this is the answer to "what is the password".
resource "aws_secretsmanager_secret_version" "db" {
  secret_id = aws_secretsmanager_secret.db.id
  secret_string = jsonencode({
    engine   = "postgres"
    port     = var.db_port
    dbname   = var.db_name
    username = var.db_username
    password = random_password.db.result
  })
}
