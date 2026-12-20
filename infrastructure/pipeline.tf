# =====================================================================
# Step 7 -- the batch pipeline.
#
# Step Functions runs two stages: the ingest Lambda from step 6, then a
# Fargate task that runs db/rebuild.sh against RDS. The task runs THE
# SAME SCRIPT AND SQL as the laptop, with DIP_TARGET=direct. That is the
# point: the 144 verify assertions keep their meaning in the cloud
# because they are the same assertions, not a reimplementation.
#
# WHY FARGATE AND NOT LAMBDA. Lambda's 15-minute ceiling is absolute.
# The rebuild loads 1.8M NOAA rows and runs 144 assertions, and NOAA
# adds a year of storms annually -- a job that fits today is a job that
# stops fitting. Fargate has no timeout and costs about a cent for a
# monthly half-hour run.
#
# WHY NOT GLUE/SPARK (which docs/architecture.md specifies). Spark
# produces Parquet in object storage well; it does not produce a
# relational serving layer. The output here is Postgres with indexes,
# constraints and a rollup table. Spark would write it row-by-row over
# JDBC, could not build the indexes, and could not run the assertions --
# so it would do the easy part slowly and leave the hard part undone.
# Cost was NOT the deciding factor: a 10-minute monthly Glue job is
# about $0.15.
# =====================================================================

resource "aws_ecr_repository" "pipeline" {
  name                 = "dip-pipeline"
  image_tag_mutability = "MUTABLE"
  image_scanning_configuration { scan_on_push = true }
}

resource "aws_ecr_lifecycle_policy" "pipeline" {
  repository = aws_ecr_repository.pipeline.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "keep the last 3 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 3 }
      action       = { type = "expire" }
    }]
  })
}

resource "aws_ecs_cluster" "main" {
  name = "dip"
  setting {
    name  = "containerInsights"
    value = "disabled" # a monthly job does not need per-second metrics, and they are billed
  }
}

resource "aws_cloudwatch_log_group" "pipeline" {
  name              = "/aws/ecs/dip-pipeline"
  retention_in_days = 30 # longer than the API's 14: a monthly job needs more than two runs of history
}

# --- networking ------------------------------------------------------

# The task reaches RDS, S3, ECR, Secrets Manager and CloudWatch. Egress
# is open because ECR and Secrets Manager are public endpoints and this
# task has no NAT; ingress is empty because nothing ever connects TO it.
resource "aws_security_group" "pipeline" {
  name        = "dip-pipeline"
  description = "Batch rebuild task"
  vpc_id      = data.aws_vpc.default.id
  tags        = { Name = "dip-pipeline" }
}

resource "aws_vpc_security_group_egress_rule" "pipeline_out" {
  security_group_id = aws_security_group.pipeline.id
  description       = "ECR, S3, Secrets Manager, RDS"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "db_from_pipeline" {
  security_group_id            = aws_security_group.db.id
  description                  = "Postgres 5432 from the rebuild task"
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  referenced_security_group_id = aws_security_group.pipeline.id
}

# --- roles -----------------------------------------------------------

# Two roles, and the split matters. The EXECUTION role belongs to the
# ECS agent: it pulls the image and resolves the secret before the
# container starts. The TASK role is what the running code gets. The
# container therefore never holds permission to read the secret -- the
# agent injects the value and the code only ever sees an env var.
resource "aws_iam_role" "pipeline_exec" {
  name = "dip-pipeline-exec"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ecs-tasks.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "pipeline_exec_managed" {
  role       = aws_iam_role.pipeline_exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "pipeline_exec_secret" {
  name = "read-db-secret"
  role = aws_iam_role.pipeline_exec.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.db.arn }]
  })
}

resource "aws_iam_role" "pipeline_task" {
  name = "dip-pipeline-task"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ecs-tasks.amazonaws.com" } }]
  })
}

# Read-only on the raw zone. The rebuild consumes raw and writes to RDS;
# it has no reason to modify the lake, so it cannot.
data "aws_iam_policy_document" "pipeline_task" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.lake.arn}/raw/*"]
  }
  statement {
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.lake.arn]
  }

  # --- promotion ------------------------------------------------------
  # pipeline/promote-instance.sh hands the API from one RDS instance to
  # another. Both writes are needed and neither is sufficient alone: the
  # parameter is what `terraform apply` reads, and the Lambda
  # environment is what actually takes effect.
  statement {
    actions = ["ssm:GetParameter", "ssm:PutParameter"]
    resources = [
      aws_ssm_parameter.db_host.arn,
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.build_host_param}",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.build_id_param}",
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${local.retired_id_param}",
    ]
  }

  # --- build instance lifecycle ---------------------------------------
  # Reading the source instance's placement, and snapshotting it. The
  # snapshot is the only action here that touches the SERVING instance,
  # and it is block-level and incremental.
  # A list call with no identifier is evaluated against every resource it
  # would return, so this one cannot be name-scoped. It is read-only and
  # returns nothing sensitive -- identifiers, sizes and timestamps.
  statement {
    actions   = ["rds:DescribeDBSnapshots"]
    resources = ["*"]
  }

  statement {
    actions = [
      "rds:DescribeDBInstances",
      "rds:ListTagsForResource",
      "rds:CreateDBSnapshot",
      "rds:AddTagsToResource",
    ]
    resources = [
      # "-pg*" rather than a reference to a specific instance: this has
      # to cover whichever instance is serving when the run starts, and
      # that is a "-pg-build-" name after the first promotion and a
      # bare "-pg" seed before it.
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:db:${var.project}-pg*",
      # The rollback snapshot provision takes at the start of a run, and
      # keeps: it seeds the build instance AND is what a rollback
      # restores from now that the old instance is deleted on promotion.
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:snapshot:${var.project}-rollback-*",
    ]
  }

  statement {
    actions = ["rds:RestoreDBInstanceFromDBSnapshot"]
    resources = [
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:db:${var.project}-pg-build-*",
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:snapshot:${var.project}-rollback-*",
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:subgrp:*",
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:pg:*",
    ]
  }

  # Name scoping alone is not enough here. A promoted instance keeps its
  # dip-pg-build-<date> name, so after the first promotion the wildcard
  # below would cover the instance actually serving traffic.
  #
  # Hence the tag condition. provision writes dip:role=build;
  # promote-instance.sh rewrites it to dip:role=serving the moment the
  # API is pointed at it. So an instance is deletable by this role only
  # while nothing has ever been served from it -- enforced by IAM, not
  # by the script that happens to be running.
  statement {
    actions = ["rds:DeleteDBInstance"]
    resources = [
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:db:${var.project}-pg-build-*",
    ]
    # "build" is a failed run's instance, deleted by cleanup; "retired"
    # is last month's serving instance, deleted by the next run's
    # provision. Neither value is ever "serving", so the instance the
    # API is actually pointed at stays undeletable by this role no
    # matter what a script decides -- which is the point of putting the
    # guard in IAM and not only in bash.
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/dip:role"
      values   = ["build", "retired"]
    }
  }

  # Only the pipeline's own rollback snapshots, so a snapshot someone
  # took by hand -- which is the one thing standing between a mistake
  # and a rebuild -- is outside this role's reach entirely.
  statement {
    actions = ["rds:DeleteDBSnapshot"]
    resources = [
      "arn:aws:rds:${var.region}:${data.aws_caller_identity.current.account_id}:snapshot:${var.project}-rollback-*",
    ]
  }

  # Scoped to the one function. UpdateFunctionConfiguration can rewrite
  # any environment variable it is given, the database password
  # included, so this must never be a wildcard.
  statement {
    actions = [
      "lambda:GetFunctionConfiguration",
      "lambda:UpdateFunctionConfiguration",
    ]
    resources = [aws_lambda_function.api.arn]
  }

  # Promotion moves the two instance-pinned RDS alarms onto the instance
  # it just promoted; see repoint_alarms in promote-instance.sh.
  #
  # DescribeAlarms has no resource-level permissions -- it is list-shaped
  # and AWS only accepts "*" -- so the write is where the scoping has to
  # live. PutMetricAlarm names exactly the two alarms the pipeline owns
  # the dimension of, which matters more than it looks: an alarm is a
  # thing that can be silently defanged, and a wildcard here would let a
  # compromised pipeline task quietly raise every threshold in the
  # account before doing anything else.
  statement {
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }

  statement {
    actions = ["cloudwatch:PutMetricAlarm"]
    resources = [
      aws_cloudwatch_metric_alarm.db_storage.arn,
      aws_cloudwatch_metric_alarm.db_queue.arn,
    ]
  }

  # Promotion changes every answer the API gives, and CloudFront holds
  # those answers for a day, so the stage that promotes clears /api/*.
  # Scoped to the one distribution. Invalidation is the only CloudFront
  # write here: it can make the site slower for a minute, never wrong.
  statement {
    actions   = ["cloudfront:CreateInvalidation"]
    resources = [aws_cloudfront_distribution.web.arn]
  }
}

resource "aws_iam_role_policy" "pipeline_task" {
  name   = "read-raw-zone"
  role   = aws_iam_role.pipeline_task.id
  policy = data.aws_iam_policy_document.pipeline_task.json
}

# --- task definition -------------------------------------------------

resource "aws_ecs_task_definition" "rebuild" {
  family                   = "dip-rebuild"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.pipeline_cpu
  memory                   = var.pipeline_memory
  execution_role_arn       = aws_iam_role.pipeline_exec.arn
  task_role_arn            = aws_iam_role.pipeline_task.arn

  runtime_platform {
    cpu_architecture        = "ARM64"
    operating_system_family = "LINUX"
  }

  ephemeral_storage {
    # Raw is ~680 MB compressed, and the NOAA year files are unzipped
    # during staging. 21 GB is Fargate's minimum configurable size and
    # costs nothing extra below that, so there is no reason to cut it
    # fine.
    size_in_gib = 21
  }

  container_definitions = jsonencode([{
    name      = "rebuild"
    image     = "${aws_ecr_repository.pipeline.repository_url}:${var.pipeline_image_tag}"
    essential = true

    environment = [
      { name = "DIP_TARGET", value = "direct" },
      # No PGHOST default. Every stage that talks to a database resolves
      # one at runtime from SSM -- run.sh from DIP_BUILD_HOST_PARAM,
      # promote/cleanup from the pointer -- and a baked-in default here
      # would be a stale address pointing at a retired instance. run.sh
      # fails loudly on an unset PGHOST, which is the behaviour wanted.
      { name = "PGPORT", value = tostring(var.db_port) },
      { name = "PGUSER", value = var.db_username },
      # The SERVING database. run.sh builds into DIP_BUILD_DB and
      # promotes to this one only on success -- see pipeline/swap.sh.
      { name = "PGDATABASE", value = var.db_name },
      { name = "DIP_BUILD_DB", value = var.db_build_name },
      # verify-full, not require. "require" promises to use TLS and
      # then trusts whatever certificate is presented, which against a
      # publicly-resolvable endpoint is a promise about the link and
      # nothing about the peer. The CA bundle is baked into the image
      # at /opt/rds-ca.pem by pipeline/Dockerfile.
      #
      # Safe across promotions because the pipeline connects by real
      # RDS endpoint, never an alias, so the certificate matches. The
      # build instance is in the same region and covered by the same
      # wildcard.
      { name = "PGSSLMODE", value = "verify-full" },
      { name = "PGSSLROOTCERT", value = "/opt/rds-ca.pem" },
      { name = "DIP_LAKE_BUCKET", value = aws_s3_bucket.lake.id },
      { name = "DATA_DIR", value = "/tmp/datasets" },
      # Both promotion paths clear the API cache with this: promote-instance.sh
      # (the monthly run) and swap.sh (a single-instance rebuild).
      { name = "DIP_CF_DISTRIBUTION_ID", value = aws_cloudfront_distribution.web.id },
    ]

    # Resolved by the ECS agent from Secrets Manager at start. The value
    # is never in the task definition, never in Terraform state for this
    # resource, and never visible in the console.
    secrets = [{
      name      = "PGPASSWORD"
      valueFrom = "${aws_secretsmanager_secret.db.arn}:password::"
    }]

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = aws_cloudwatch_log_group.pipeline.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "rebuild"
      }
    }
  }])
}

# --- alerting --------------------------------------------------------

# A verify gate nobody hears about is decoration. This is the only thing
# that turns "the run failed" into something you find out about.
resource "aws_sns_topic" "pipeline_alerts" {
  name = "dip-pipeline-alerts"
}

resource "aws_sns_topic_subscription" "pipeline_email" {
  topic_arn = aws_sns_topic.pipeline_alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# --- state machine ---------------------------------------------------

resource "aws_iam_role" "states" {
  name = "dip-states"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "states.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "states" {
  name = "run-pipeline"
  role = aws_iam_role.states.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.ingest.arn },
      { Effect = "Allow", Action = ["ecs:RunTask", "ecs:StopTask", "ecs:DescribeTasks"], Resource = "*" },
      {
        Effect   = "Allow",
        Action   = "iam:PassRole",
        Resource = [aws_iam_role.pipeline_exec.arn, aws_iam_role.pipeline_task.arn]
      },
      # .sync integration watches the task through a managed EventBridge
      # rule, which Step Functions creates on first use.
      {
        Effect   = "Allow",
        Action   = ["events:PutTargets", "events:PutRule", "events:DescribeRule"],
        Resource = "arn:aws:events:${var.region}:${data.aws_caller_identity.current.account_id}:rule/StepFunctionsGetEventsForECSTaskRule"
      },
      { Effect = "Allow", Action = "sns:Publish", Resource = aws_sns_topic.pipeline_alerts.arn },
    ]
  })
}

# Step Functions logging needs its own grant, and AWS requires these on
# "*": they are account-level log-DELIVERY APIs rather than operations
# on a particular log group, so they cannot be scoped to one. Narrowing
# the resource here fails with "not authorized to access the Log
# Destination" at CreateStateMachine, which is what happened first time.
resource "aws_iam_role_policy" "states_logging" {
  name = "state-machine-logging"
  role = aws_iam_role.states.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogDelivery",
        "logs:GetLogDelivery",
        "logs:UpdateLogDelivery",
        "logs:DeleteLogDelivery",
        "logs:ListLogDeliveries",
        "logs:PutResourcePolicy",
        "logs:DescribeResourcePolicies",
        "logs:DescribeLogGroups",
      ]
      Resource = "*"
    }]
  })
}

locals {
  # Every stage runs the same image with a different entrypoint, so they
  # share one network configuration.
  pipeline_network = {
    AwsvpcConfiguration = {
      Subnets        = data.aws_subnets.default.ids
      SecurityGroups = [aws_security_group.pipeline.id]
      AssignPublicIp = "ENABLED"
    }
  }

  build_host_param = "/${var.project}/db/build-host"
  build_id_param   = "/${var.project}/db/build-instance-id"
  # Written by promote (the instance it just replaced), read by the NEXT
  # run's provision stage, which deletes it. Without this the pipeline
  # would add an instance a month and never remove one.
  retired_id_param = "/${var.project}/db/retired-instance-id"
}

resource "aws_sfn_state_machine" "pipeline" {
  name     = "dip-pipeline"
  role_arn = aws_iam_role.states.arn

  definition = jsonencode({
    Comment = "Mirror the sources, then rebuild and verify the database."
    StartAt = "Ingest"
    States = {
      Ingest = {
        Type     = "Task"
        Resource = "arn:aws:states:::lambda:invoke"
        Parameters = {
          FunctionName = aws_lambda_function.ingest.arn
          Payload      = { sources = ["noaa", "fema", "census", "nws"] }
        }
        # The ingest function raises on any source failure, which is
        # right: rebuilding from a half-mirrored lake would produce
        # numbers that look fine and are not.
        Retry = [{
          ErrorEquals     = ["States.TaskFailed", "Lambda.ServiceException", "Lambda.TooManyRequestsException"]
          IntervalSeconds = 60
          MaxAttempts     = 2
          BackoffRate     = 2
        }]
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.error", Next = "Alert" }]
        ResultPath = "$.ingest"
        Next       = "Provision"
      }

      # --- build on its own instance ---------------------------------
      # Not on the serving one. Measured 2026-12-18: raising work_mem
      # cut temp spill from 6,499 MB to 80 MB and the site STILL ran a
      # 5.2s median with three hard failures, because the contention
      # only moved from BufFileRead to DataFileRead. One db.t4g.micro
      # cannot do both jobs, and no amount of tuning changes that.
      Provision = {
        Type     = "Task"
        Resource = "arn:aws:states:::ecs:runTask.sync"
        Parameters = {
          Cluster              = aws_ecs_cluster.main.arn
          TaskDefinition       = aws_ecs_task_definition.rebuild.arn
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.pipeline_network
          Overrides = {
            ContainerOverrides = [{
              # Command, not EntryPoint: Step Functions' ECS
              # integration rejects EntryPoint outright
              # (SCHEMA_VALIDATION_FAILED), so the image's entrypoint is
              # a dispatcher and the stage arrives as its argument.
              Name    = "rebuild"
              Command = ["provision"]
              Environment = [
                # DIP_SOURCE_INSTANCE is deliberately NOT set: the script
                # derives it from the serving pointer, which after the
                # first promotion is no longer aws_db_instance.main.
                { Name = "DIP_BUILD_HOST_PARAM", Value = local.build_host_param },
                { Name = "DIP_BUILD_ID_PARAM", Value = local.build_id_param },
                { Name = "DIP_RETIRED_ID_PARAM", Value = local.retired_id_param },
                { Name = "DIP_BUILD_INSTANCE_CLASS", Value = var.build_instance_class },
              ]
            }]
          }
        }
        # Snapshot plus restore plus boot. Observed ~12 min for 20 GB;
        # 45 is a ceiling, not an expectation.
        TimeoutSeconds = 2700
        Catch          = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.error", Next = "Cleanup" }]
        ResultPath     = "$.provision"
        Next           = "Rebuild"
      }

      Rebuild = {
        Type     = "Task"
        Resource = "arn:aws:states:::ecs:runTask.sync"
        Parameters = {
          Cluster              = aws_ecs_cluster.main.arn
          TaskDefinition       = aws_ecs_task_definition.rebuild.arn
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.pipeline_network
          Overrides = {
            ContainerOverrides = [{
              Name    = "rebuild"
              Command = ["rebuild"]
              Environment = [
                # PGHOST cannot be baked in: the instance did not exist
                # when this was deployed. run.sh reads the endpoint
                # back, because ecs:runTask.sync gives one task no way
                # to hand a value to the next.
                { Name = "DIP_BUILD_HOST_PARAM", Value = local.build_host_param },
                # Empty on purpose. Building into a scratch database and
                # renaming only earns its keep when the build shares an
                # instance with the API; here nothing reads this one
                # until it is promoted, so build straight into it.
                { Name = "DIP_BUILD_DB", Value = "" },
              ]
            }]
          }
        }
        TimeoutSeconds = 10800
        Catch          = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.error", Next = "Cleanup" }]
        ResultPath     = "$.rebuild"
        Next           = "Promote"
      }

      # Only reached when rebuild.sh exited 0, which means its own gate
      # passed: 140 assertions, 0 failures, 0 errors.
      Promote = {
        Type     = "Task"
        Resource = "arn:aws:states:::ecs:runTask.sync"
        Parameters = {
          Cluster              = aws_ecs_cluster.main.arn
          TaskDefinition       = aws_ecs_task_definition.rebuild.arn
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.pipeline_network
          Overrides = {
            ContainerOverrides = [{
              Name    = "rebuild"
              Command = ["promote", "@param:${local.build_host_param}", "--yes"]
              Environment = [
                { Name = "DIP_API_HEALTH", Value = "https://${aws_cloudfront_distribution.web.domain_name}/api/health" },
                { Name = "DIP_RETIRED_ID_PARAM", Value = local.retired_id_param },
                { Name = "DIP_ROLLBACK_KEEP", Value = tostring(var.rollback_snapshots_kept) },
              ]
            }]
          }
        }
        TimeoutSeconds = 900
        Catch          = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.error", Next = "Cleanup" }]
        ResultPath     = "$.promote"
        Next           = "Done"
      }

      # Deletes the build instance, and ONLY a build instance -- the
      # script refuses anything not tagged dip:role=build, and refuses
      # whatever the API is currently pointed at. Reached on any failure
      # before the promotion succeeds, which is exactly when the build
      # has never served traffic.
      #
      # The previous SERVING instance is deliberately not touched here.
      # It is the rollback, and deleting a database that was live ten
      # minutes ago is not a decision to automate.
      Cleanup = {
        Type     = "Task"
        Resource = "arn:aws:states:::ecs:runTask.sync"
        Parameters = {
          Cluster              = aws_ecs_cluster.main.arn
          TaskDefinition       = aws_ecs_task_definition.rebuild.arn
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.pipeline_network
          Overrides = {
            ContainerOverrides = [{
              Name    = "rebuild"
              Command = ["cleanup"]
              Environment = [
                { Name = "DIP_BUILD_ID_PARAM", Value = local.build_id_param },
              ]
            }]
          }
        }
        TimeoutSeconds = 900
        # A cleanup that fails must not swallow the original error.
        Catch      = [{ ErrorEquals = ["States.ALL"], ResultPath = "$.cleanupError", Next = "Alert" }]
        ResultPath = "$.cleanup"
        Next       = "Alert"
      }

      Alert = {
        Type     = "Task"
        Resource = "arn:aws:states:::sns:publish"
        Parameters = {
          TopicArn    = aws_sns_topic.pipeline_alerts.arn
          Subject     = "dip pipeline FAILED"
          "Message.$" = "States.Format('The disaster-intelligence pipeline failed.\n\nExecution: {}\nError: {}\n\nLogs: /aws/ecs/dip-pipeline and /aws/lambda/dip-ingest', $$.Execution.Name, $.error)"
        }
        Next = "Failed"
      }

      Failed = { Type = "Fail", Error = "PipelineFailed", Cause = "See the SNS alert and CloudWatch logs." }
      Done   = { Type = "Succeed" }
    }
  })

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.states.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }
}

resource "aws_cloudwatch_log_group" "states" {
  name              = "/aws/states/dip-pipeline"
  retention_in_days = 30
}

# --- schedule --------------------------------------------------------

# Monthly. The upstream data does not move faster than that: Census
# publishes vintages annually, FEMA trickles in continuously but the
# county rollups only shift materially over months, and NOAA's
# re-issues are sporadic. A nightly job would mostly re-check unchanged
# files -- which the conditional fetch makes cheap, but not free.
# The schedule now starts the whole PIPELINE, not just the mirror.
# Pointing it at the ingest Lambda as well would run ingest twice -- once
# on its own and once as the state machine's first state.
resource "aws_scheduler_schedule" "pipeline_monthly" {
  name                         = "dip-pipeline-monthly"
  state                        = var.pipeline_schedule_enabled ? "ENABLED" : "DISABLED"
  schedule_expression          = "cron(0 7 3 * ? *)"
  schedule_expression_timezone = "UTC"
  flexible_time_window { mode = "OFF" }

  target {
    arn      = aws_sfn_state_machine.pipeline.arn
    role_arn = aws_iam_role.scheduler.arn

    # No retry here. The state machine already retries ingest and
    # alerts on failure; a second layer of retries would re-run a full
    # rebuild that the gate has already rejected.
    retry_policy {
      maximum_retry_attempts = 0
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name = "dip-scheduler"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "scheduler.amazonaws.com" }
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id }
      }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler_invoke" {
  name = "start-pipeline"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "states:StartExecution"
      Resource = aws_sfn_state_machine.pipeline.arn
    }]
  })
}
