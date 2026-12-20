variable "project" {
  description = "Tag + name prefix for every resource."
  type        = string
  default     = "dip"
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "profile" {
  description = "Local AWS CLI profile name."
  type        = string
  default     = "dip"
}

# owner/name. Pins which repository may assume the CI roles; a wildcard
# here would let any repository on GitHub deploy to this account.
variable "github_repo" {
  description = "GitHub repository allowed to assume the CI/CD roles, as owner/name."
  type        = string
  default     = "YC26775/disaster-intelligence-platform"
}

variable "alert_email" {
  description = "Where budget alerts go. Required -- a budget nobody is told about is decoration."
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be a single valid email address."
  }
}

variable "monthly_budget_usd" {
  description = "Gross monthly spend ceiling, before credits are applied."
  type        = number
  default     = 20
}

# --- database --------------------------------------------------------

variable "db_allowed_cidr" {
  description = <<-DESC
    The ONE CIDR allowed to reach Postgres on 5432. A home ISP address is
    dynamic -- when it changes, connections hang (a dropped packet, not a
    refusal) and this value has to be updated. `curl https://checkip.amazonaws.com`
    gives the current one.
  DESC
  type        = string

  validation {
    condition     = can(cidrnetmask(var.db_allowed_cidr))
    error_message = "db_allowed_cidr must be valid CIDR notation, e.g. 203.0.113.4/32."
  }

  # A single host only. The failure this guards against is the hurried one:
  # the home address changes, psql hangs, and the quick fix is 0.0.0.0/0,
  # which puts the database login in front of the whole internet. If more
  # than one address genuinely needs access, add a rule, not a wider block.
  validation {
    condition     = can(cidrnetmask(var.db_allowed_cidr)) && endswith(var.db_allowed_cidr, "/32")
    error_message = "db_allowed_cidr must be a single address (/32). Use `curl https://checkip.amazonaws.com` for the current one."
  }
}

variable "db_instance_class" {
  description = "RDS instance class. t4g.micro is ~$12/mo on-demand and the floor for Graviton Postgres."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_engine_version" {
  description = "Postgres major.minor. 16.x matches the postgres:16 image in docker-compose.yml."
  type        = string
  default     = "16.16"
}

variable "db_allocated_storage" {
  description = "GB. 20 is the gp3 minimum; the serving layer measures ~2.1 GB."
  type        = number
  default     = 20
}

variable "db_port" {
  description = "Postgres port. Also the port of every instance the pipeline restores, because a snapshot restore keeps it."
  type        = number
  default     = 5432
}

# Terraform does not own the serving instance -- see the note in rds.tf.
# This exists so the BOOTSTRAP path is real code rather than a paragraph:
# on an empty account, set it true, apply to get a first instance, point
# /dip/db/serving-host at it, then set it back to false. On an account
# that already has a serving instance, true would build a second one.
variable "create_seed_db" {
  description = "Create the first serving instance. Only true when bootstrapping an empty account."
  type        = bool
  default     = false
}

variable "db_name" {
  description = "Initial database name. Matches the local `disaster` database."
  type        = string
  default     = "disaster"
}

variable "db_username" {
  description = "Master username. Not `postgres` -- that is the first name any scanner tries against a public endpoint."
  type        = string
  default     = "dipadmin"
}

variable "db_backup_retention_days" {
  description = <<-DESC
    Days of automated backups / PITR. Backup storage up to the allocated
    volume size is free and this database is ~2 GB, so 7 days costs $0.

    It was 1 on the account's first apply: the AWS Free plan rejects
    anything higher with FreeTierRestrictionError. Raised to 7 once the
    account was upgraded to the Paid plan (2026-12-15). If a future apply
    fails on this value, the account is back on a restricted plan.
  DESC
  type        = number
  default     = 7
}

# --- api -------------------------------------------------------------

variable "api_image_tag" {
  description = <<-DESC
    Tag of the container image in ECR that the function runs. Changing
    this is what deploys new code: Lambda resolves the tag to a digest at
    update time, so re-pushing the SAME tag does NOT redeploy. Use a
    content-addressed tag (a git SHA) rather than `latest` for anything
    you need to roll back.
  DESC
  type        = string
  default     = "latest"
}

variable "api_cors_origins" {
  description = <<-DESC
    Origins allowed to call the API directly. Only needed while the
    frontend and the API are on different origins -- once CloudFront
    serves both (step 5), the browser makes same-origin requests and
    this can be emptied.
  DESC
  type        = list(string)
  default     = ["http://localhost:5173"]
}


# --- pipeline --------------------------------------------------------

variable "pipeline_image_tag" {
  description = "Tag of the dip-pipeline image the rebuild task runs. Set by scripts/deploy-pipeline.sh."
  type        = string
  default     = "latest"
}

variable "pipeline_cpu" {
  description = <<-DESC
    Fargate CPU units for the rebuild task. The work is mostly waiting on
    Postgres, with gunzip of 31 NOAA files the only real local load, so
    1 vCPU is ample; the cost of a monthly half-hour run is about a cent
    either way.
  DESC
  type        = number
  default     = 1024
}

variable "pipeline_memory" {
  description = "Fargate memory (MiB). Must pair with pipeline_cpu per Fargate's allowed combinations."
  type        = number
  default     = 2048
}

variable "db_build_name" {
  description = <<-DESC
    Scratch database the monthly rebuild is built into, promoted to
    db_name only once rebuild.sh exits 0 with the verify gate passed.

    This exists because rebuild.sh is destructive: it drops every curated
    table, county_year_summary included, which the API reads on every
    request. Building in place would take the site down for the whole
    85-minute run and leave it down if the run failed partway.

    Set this to "" to build directly into db_name instead -- the old
    behaviour, and still what a local rebuild does.
  DESC
  type        = string
  default     = "disaster_build"
}

variable "pipeline_schedule_enabled" {
  description = <<-DESC
    Whether the monthly pipeline fires on its own. 07:00 UTC on the 3rd.

    Disabled 2026-12-18, re-enabled 2026-12-19.

    It was disabled because rebuild-then-swap isolates the DATA -- the
    serving database is untouched until the gate passes -- and does
    nothing about I/O. Build and serve shared one db.t4g.micro, and a
    live run drove DiskQueueDepth to 8.6 while CPU sat at 8%. New
    connections stopped completing inside the API's 5s pool timeout and
    the site returned 500s for as long as the rebuild ran. Raising
    work_mem cut temp spill from 6,499 MB to 80 MB and did NOT fix it:
    the contention moved from BufFileRead to DataFileRead and the median
    stayed at 5.2s. Isolating the data was never the problem.

    What fixed it was giving the build its own instance. Measured on the
    first full chain, 2026-12-18/19: four stages in 1h20m, the site at a
    0.27s median across 80 probes with zero non-200s, and a promotion
    that moved the API to fresh data in 90 seconds. The only contact
    with the serving instance is the opening snapshot, which cost a
    DiskQueueDepth of 2.74.

    Safe to leave alone because a run now cleans up after itself: promote
    retires the instance it replaced and the next run deletes it, so the
    count stays at two rather than growing by one a month.
  DESC
  type        = bool
  default     = true
}

# One instance, not two. A warm spare bills the same as a worker --
# ~$14/month at $0.016/hr plus $0.115/GB-mo -- and buying a 90-second
# rollback instead of a ~15-minute one is not worth doubling the RDS
# bill on a project with a $20/month ceiling. Stopping the spare is not
# an alternative: RDS restarts a stopped instance after seven days,
# which does not reach the next monthly run.
#
# So promote deletes the outgoing instance and the rollback point is a
# snapshot instead. 1 keeps only the newest, which is ~7 GB and sits
# inside the free backup allowance (100% of provisioned storage, so 20
# GB here). Each extra is ~$0.70/month beyond that allowance and buys a
# rollback to a month nobody wants to be serving.
variable "rollback_snapshots_kept" {
  description = "How many pipeline rollback snapshots to keep. The newest is always this run's."
  type        = number
  default     = 1

  validation {
    condition     = var.rollback_snapshots_kept >= 1
    error_message = "Keep at least one: 0 would delete the rollback point this run just created."
  }
}

variable "build_instance_class" {
  description = <<-DESC
    Instance class for the throwaway build instance.

    It exists for ~2 hours a month, so this is nearly free to size up:
    db.t4g.micro is ~$0.016/hr, db.t4g.medium ~$0.065/hr. A whole
    3-hour run on medium costs about 20 cents.

    Left at micro to keep the first scheduled run comparable with the
    measurements taken on 2026-12-18 -- 85 minutes, of which 57 were
    the zone bridge, bottlenecked on DataFileRead against 180MB of
    shared_buffers. Raising this is the obvious next lever once a run
    has completed end to end, and unlike every other tuning option it
    cannot affect the serving instance at all.
  DESC
  type        = string
  default     = "db.t4g.micro"
}
