# =====================================================================
# Serving database — RDS Postgres.
#
# This is a REBUILDABLE PROJECTION, not a system of record. The source of
# truth is the government files plus the SQL in db/, and `db/rebuild.sh`
# reconstructs the whole thing and proves it with 144 assertions. Several
# decisions below only make sense in that light: no deletion protection,
# no final snapshot, single-AZ. Losing this instance costs a rebuild, not
# data.
#
# NETWORKING — private in practice, public for one person.
# Everything automated already reaches this instance from inside the VPC,
# by security-group reference: the read API Lambda (api.tf) and the
# rebuild task (pipeline.tf). Neither needs a NAT Gateway -- the Lambda
# talks only to RDS, and the task runs in a public subnet for its own
# egress.
#
# publicly_accessible stays true for exactly one consumer: psql and the
# verify suites from the operator's laptop, allowed by a single /32
# (var.db_allowed_cidr, validated to be nothing wider). Every other
# source is dropped at the security group, and SSL is forced at the
# server. The cost is $3.65/mo for the address; see docs/cost.md §6.
#
# Going fully private means flipping this flag AND the
# --publicly-accessible in pipeline/provision-build-instance.sh and
# pipeline/promote-instance.sh, since the pipeline creates the serving
# instance each month. Hands-on queries would then go through SSM or a
# bastion, including during the rollback in docs/runbook.md §5.
# =====================================================================

# The default VPC. Using it rather than building one is the same call as
# above: a hand-rolled VPC here would add NAT/IGW/route-table surface for
# no gain. Nothing in it needs more than security groups to stay apart.
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

resource "aws_db_subnet_group" "main" {
  name        = "${var.project}-db"
  description = "Default-VPC subnets for the ${var.project} serving database."
  subnet_ids  = data.aws_subnets.default.ids
}

# --- network access ---------------------------------------------------
resource "aws_security_group" "db" {
  name        = "${var.project}-db"
  description = "Postgres 5432, one source address only."
  vpc_id      = data.aws_vpc.default.id
}

# Separate rule resources rather than inline blocks: inline ingress/egress
# inside aws_security_group fights with anything that edits the group out
# of band, and Terraform then reverts it on every apply.
resource "aws_vpc_security_group_ingress_rule" "db_from_me" {
  security_group_id = aws_security_group.db.id
  # EC2 restricts this string to a-zA-Z0-9._-:/()#,@[]+=&;{}!$* -- no apostrophes.
  description = "Postgres 5432 from the allowed operator address"
  cidr_ipv4   = var.db_allowed_cidr
  from_port   = 5432
  to_port     = 5432
  ip_protocol = "tcp"
}

# No egress rule at all. Terraform's aws_security_group defaults to NO
# egress when none is declared, and a database that initiates nothing
# outbound needs none. (This is the opposite of the console default.)

# --- engine configuration ---------------------------------------------
resource "aws_db_parameter_group" "main" {
  name        = "${var.project}-pg16"
  family      = "postgres16"
  description = "Force TLS and log slow queries."

  # NOT optional with a public endpoint. Without this a client can
  # negotiate an unencrypted connection and the password crosses the
  # internet in the clear. `sslmode=require` on the client is the client
  # PROMISING to use TLS; this is the server REFUSING anything else.
  # apply_method is explicit because rds.force_ssl is a STATIC parameter:
  # RDS can only adopt it at a reboot and reports it back as
  # "pending-reboot". Terraform defaults the field to "immediate", so
  # leaving it off produces a diff on every single plan, forever.
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  # Anything over 1s gets logged. The API's own target is p95 < 500ms, so
  # a query past a second is a bug worth seeing in CloudWatch.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }
}

# --- the seed instance ------------------------------------------------
# count, because after the first promotion Terraform does not own the
# instance that is serving: the pipeline restores a new one each month
# and repoints the API at it (see the note below). An instance resource
# pinned to one identifier would then describe a retired machine, and
# retiring THAT machine would need state surgery.
#
# So instance lifecycle belongs to the pipeline, and what stays here is
# everything an instance plugs into -- subnet group, parameter group,
# security group, credentials -- all of which the restored instances
# inherit from the snapshot and keep using. The one thing Terraform
# cannot bootstrap this way is the FIRST instance, which is what
# create_seed_db is for.
resource "aws_db_instance" "main" {
  count = var.create_seed_db ? 1 : 0

  identifier = "${var.project}-pg"

  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  # gp3 at the 20 GB floor. Not gp2: gp3 is cheaper per GB and its
  # baseline IOPS do not scale with volume size, so a small volume is not
  # also a slow one.
  storage_type          = "gp3"
  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = 0 # no autoscaling -- storage that grows silently is a bill that grows silently
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.db_username
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.main.name
  publicly_accessible    = true # see the networking note at the top
  port                   = var.db_port

  multi_az = false # a portfolio demo does not need an AZ failover at 2x the price

  # Backup storage up to the allocated volume size is free, so on a PAID
  # account this would be 7 days of PITR for $0. It is 1 because this
  # account is on the AWS FREE PLAN, which rejects more with
  # FreeTierRestrictionError. Raise it after upgrading to the Paid plan.
  backup_retention_period    = var.db_backup_retention_days
  backup_window              = "07:00-08:00" # ~1-2am US Central, before the maintenance window
  maintenance_window         = "Mon:08:00-Mon:09:00"
  auto_minor_version_upgrade = true

  # Both false BECAUSE the database is rebuildable. A final snapshot of a
  # projection protects nothing the repo does not already hold, and
  # deletion protection would make `terraform destroy` -- the main cost
  # lever on a credit-funded account -- fail.
  skip_final_snapshot = true
  deletion_protection = false

  # Changes land now rather than waiting for the maintenance window. On a
  # live production database this would be false.
  apply_immediately = true

  # Enhanced monitoring and Performance Insights both bill beyond their
  # free tiers and neither is useful before there is traffic. Add them in
  # step 8 if the CloudWatch basics are not enough.
  monitoring_interval          = 0
  performance_insights_enabled = false

  tags = { Name = "${var.project}-serving-db" }
}

# --- which instance is serving ----------------------------------------
# Promotion replaces the serving INSTANCE, not just its contents: an ETL
# and the API cannot share one db.t4g.micro (measured 2026-12-18 --
# 6,499 MB of temp spill fixed, and the site still ran a 5.2s median
# because both ended up competing on DataFileRead). So the build runs on
# its own instance and the API is pointed at it afterwards.
#
# That makes the serving host something the PIPELINE decides, not
# something Terraform computes. Hence a parameter Terraform seeds once
# and then only reads: ignore_changes keeps apply from dragging the host
# back to a stale value, and the data source below means a plan after a
# promotion is still clean.
#
# The literal below is only ever written on an empty account where no
# instance exists yet to point at. Anywhere else ignore_changes means
# the pipeline's value stands and this expression is never evaluated
# against the live parameter.
#
# Not a Route 53 CNAME, which is the more usual alias for this. The DSN
# in backend/app/config.py sets sslmode explicitly, and db_sslmode
# defaults to "prefer": encrypted, hostname unverified. An alias works
# fine today, but it would foreclose moving to verify-full later: the
# RDS certificate covers *.<resource-id>.us-east-1.rds.amazonaws.com
# and would not cover the alias. Keeping real endpoints leaves that
# door open.
resource "aws_ssm_parameter" "db_host" {
  name        = "/${var.project}/db/serving-host"
  description = "Endpoint of the instance currently serving the API. Written by the pipeline on promotion."
  type        = "String"
  value       = var.create_seed_db ? one(aws_db_instance.main[*].address) : "pending-first-promotion"

  lifecycle {
    ignore_changes = [value]
  }
}

data "aws_ssm_parameter" "db_host" {
  name = aws_ssm_parameter.db_host.name
}
