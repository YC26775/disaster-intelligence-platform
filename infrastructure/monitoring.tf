# Alarms and a dashboard, built from what actually broke this month
# rather than from a generic checklist.
#
# The reference incident is 2026-12-18, when the rebuild ran IN PLACE on
# the serving instance. What CloudWatch recorded, and what every
# threshold below is calibrated against:
#
#   CloudFront 5xxErrorRate     100%        (three separate hours)
#   API Gateway 5xx             64 / hour
#   API Gateway Latency max     30,002 ms   (the integration timeout)
#   Lambda Errors               13 / hour
#   Lambda Duration average     11,277 ms
#   RDS DiskQueueDepth          23.47
#   RDS WriteLatency            1.63 s
#
# Healthy, measured on the same stack after the pipeline moved to an
# isolated build instance: 0 5xx, 0 Lambda errors, DiskQueueDepth 0.66,
# API latency ~270 ms median. The gap between those two columns is wide
# enough that nothing here needs a carefully tuned threshold.

locals {
  # The serving instance is replaced every month, so its identifier is
  # not a constant anywhere in this config -- it is whatever the SSM
  # pointer currently names. Derive it from the hostname:
  #   dip-pg-build-202612190459.car4kckg0cga.us-east-1.rds.amazonaws.com
  # The pipeline repoints these alarms itself at promotion time (see
  # pipeline/promote-instance.sh), which is why every RDS alarm below
  # ignores changes to its dimensions -- otherwise terraform and the
  # pipeline would take turns undoing each other.
  serving_db_id = split(".", data.aws_ssm_parameter.db_host.value)[0]

  # Reusing the pipeline topic rather than making a general one. The
  # subscription is an email that had to be confirmed by hand, and
  # renaming the topic would force a new one and a new confirmation
  # click for no gain. The name is now narrower than its job.
  alerts = aws_sns_topic.pipeline_alerts.arn
}

# --- what the user sees ----------------------------------------------
# These three are the ones that mean "the site is broken right now".
# They are deliberately about symptoms, not causes: they are blind to
# which database instance is serving, so they keep working across a
# promotion without being repointed.

resource "aws_cloudwatch_metric_alarm" "cloudfront_5xx" {
  alarm_name        = "${var.project}-edge-5xx"
  alarm_description = "CloudFront is serving errors. Reached 100% during the 2026-12-18 in-place rebuild; normally 0."

  namespace   = "AWS/CloudFront"
  metric_name = "5xxErrorRate"
  dimensions = {
    DistributionId = aws_cloudfront_distribution.web.id
    Region         = "Global"
  }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  # No requests at all is not an error -- this site has long idle hours.
  treat_missing_data = "notBreaching"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name        = "${var.project}-api-5xx"
  alarm_description = "The API is returning 5xx. Peaked at 64/hour on 2026-12-18; the steady state is zero."

  namespace   = "AWS/ApiGateway"
  metric_name = "5xx"
  dimensions  = { ApiId = aws_apigatewayv2_api.api.id }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]
}

resource "aws_cloudwatch_metric_alarm" "api_latency" {
  alarm_name        = "${var.project}-api-slow"
  alarm_description = "p99 request latency above 5s. Hit the 30s integration timeout on 2026-12-18; healthy p99 is well under 2s."

  namespace   = "AWS/ApiGateway"
  metric_name = "Latency"
  dimensions  = { ApiId = aws_apigatewayv2_api.api.id }

  extended_statistic = "p99"
  period             = 300
  # Two periods, because one slow Lambda cold start is not an incident.
  # A cold start was measured at ~7s and must not page anyone.
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 5000
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]
}

# --- the function behind it ------------------------------------------

resource "aws_cloudwatch_metric_alarm" "lambda_errors" {
  alarm_name        = "${var.project}-api-lambda-errors"
  alarm_description = "The API function is raising. 13/hour during the incident, 0 otherwise."

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.api.function_name }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 3
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]
}

resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  alarm_name        = "${var.project}-api-lambda-throttled"
  alarm_description = "Concurrency limit reached. Has never been non-zero -- peak concurrency measured at 6 -- so any value here is new information."

  namespace   = "AWS/Lambda"
  metric_name = "Throttles"
  dimensions  = { FunctionName = aws_lambda_function.api.function_name }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
}

# --- the database ----------------------------------------------------
# Repointed by the pipeline at promotion. See the note on
# local.serving_db_id above for why the dimensions are ignored here.

resource "aws_cloudwatch_metric_alarm" "db_storage" {
  alarm_name        = "${var.project}-db-storage-low"
  alarm_description = "Under 3 GB free on the serving instance. Provisioned 20 GB; the steady state is ~13.7 GB free and the deepest measured dip during a rebuild was 10.75 GB, so this only fires on something genuinely new."

  namespace   = "AWS/RDS"
  metric_name = "FreeStorageSpace"
  dimensions  = { DBInstanceIdentifier = local.serving_db_id }

  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 2
  threshold           = 3 * 1024 * 1024 * 1024
  comparison_operator = "LessThanThreshold"
  # An instance that stops reporting has been deleted or is restarting;
  # hold the last state rather than inventing an outage.
  treat_missing_data = "missing"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]

  lifecycle { ignore_changes = [dimensions] }
}

resource "aws_cloudwatch_metric_alarm" "db_queue" {
  alarm_name        = "${var.project}-db-saturated"
  alarm_description = "Disk queue above 8 for 15 minutes on the SERVING instance. This is the metric that described the 2026-12-18 outage (peak 23.47) while CPU looked unremarkable at 61%. Serving-only load sits at 0.66."

  namespace   = "AWS/RDS"
  metric_name = "DiskQueueDepth"
  dimensions  = { DBInstanceIdentifier = local.serving_db_id }

  statistic = "Average"
  period    = 300
  # Fifteen minutes, not five. A build instance legitimately reaches 9.4
  # while the rebuild runs, and although the alarm follows the serving
  # pointer and so should never see that load, the margin costs nothing.
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 8
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"

  alarm_actions = [local.alerts]
  ok_actions    = [local.alerts]

  lifecycle { ignore_changes = [dimensions] }
}

# Deliberately NOT alarmed: CPUCreditBalance.
#
# It is a real signal -- it sat at exactly 0 for the whole rebuild, which
# is most of why the rebuild takes an hour: the instance spends it
# throttled to baseline. But the instance promoted into service is the
# one that just did the rebuild, so it arrives with its credits spent
# (74 of them, recovering at roughly 6/hour when last measured). An
# alarm on a low balance would therefore fire every month, on schedule,
# describing a condition that is expected and already paid for.
#
# Surplus credits charged is 0.00, so this costs nothing today -- the
# instance is in standard mode and throttles rather than billing. The
# user-visible consequence, if there is one, shows up in the api-slow
# alarm above. The metric is on the dashboard so it can be read when
# something else prompts a look.

# --- the pipeline ----------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "pipeline_failed" {
  alarm_name        = "${var.project}-pipeline-failed"
  alarm_description = "A pipeline execution failed. The state machine also publishes to this topic from its own Catch; this alarm covers the failures that never reach a Catch, such as the state machine timing out."

  namespace   = "AWS/States"
  metric_name = "ExecutionsFailed"
  dimensions  = { StateMachineArn = aws_sfn_state_machine.pipeline.arn }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
}

resource "aws_cloudwatch_metric_alarm" "pipeline_timed_out" {
  alarm_name        = "${var.project}-pipeline-timed-out"
  alarm_description = "A pipeline execution hit its timeout. The rebuild stage allows 3 hours and has measured 60 minutes."

  namespace   = "AWS/States"
  metric_name = "ExecutionsTimedOut"
  dimensions  = { StateMachineArn = aws_sfn_state_machine.pipeline.arn }

  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = [local.alerts]
}

# --- dashboard -------------------------------------------------------
# Ordered the way you would actually read it during an incident: what
# the user sees, then the function, then the database, then the monthly
# job. The RDS rows use SEARCH() rather than a pinned identifier, so
# they keep working after a promotion with no apply -- and during a run
# they show the build instance and the serving instance side by side,
# which is the clearest possible picture of the isolation working.

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = var.project

  dashboard_body = jsonencode({
    widgets = [
      {
        type = "text", x = 0, y = 0, width = 24, height = 3
        properties = {
          markdown = join("\n", [
            "# Disaster Intelligence Platform",
            "Read top to bottom: **what the user sees** -> **the function** -> **the database** -> **the monthly job**.",
            "",
            "The reference incident is 2026-12-18, when the rebuild ran in place on the serving instance: 100% edge errors, 30s timeouts, disk queue 23. ",
            "The rebuild now runs on a separate instance. During a run the RDS rows below show two lines -- the busy one is the build instance, and the flat one is the database actually serving the site."
          ])
        }
      },

      {
        type = "metric", x = 0, y = 3, width = 12, height = 6
        properties = {
          title  = "Edge: what the user actually gets"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/CloudFront", "5xxErrorRate", "DistributionId", aws_cloudfront_distribution.web.id, "Region", "Global", { stat = "Average", label = "5xx %", color = "#d62728" }],
            [".", "4xxErrorRate", ".", ".", ".", ".", { stat = "Average", label = "4xx %", color = "#ff7f0e" }],
            [".", "Requests", ".", ".", ".", ".", { stat = "Sum", label = "requests", yAxis = "right", color = "#1f77b4" }],
          ]
          yAxis = { left = { min = 0, label = "percent" }, right = { min = 0, label = "requests" } }
          annotations = {
            horizontal = [{ label = "edge-5xx alarm", value = 5, color = "#d62728" }]
          }
        }
      },

      {
        type = "metric", x = 12, y = 3, width = 12, height = 6
        properties = {
          title  = "API Gateway: requests and errors"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/ApiGateway", "Count", "ApiId", aws_apigatewayv2_api.api.id, { stat = "Sum", label = "requests", color = "#1f77b4" }],
            [".", "4xx", ".", ".", { stat = "Sum", label = "4xx", color = "#ff7f0e" }],
            [".", "5xx", ".", ".", { stat = "Sum", label = "5xx", color = "#d62728" }],
          ]
          yAxis = { left = { min = 0 } }
          annotations = {
            horizontal = [{ label = "api-5xx alarm", value = 5, color = "#d62728" }]
          }
        }
      },

      {
        type = "metric", x = 0, y = 9, width = 12, height = 6
        properties = {
          title  = "Latency (p50 / p99) -- 30,000 ms is the integration timeout"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/ApiGateway", "Latency", "ApiId", aws_apigatewayv2_api.api.id, { stat = "p50", label = "p50", color = "#2ca02c" }],
            ["...", { stat = "p99", label = "p99", color = "#d62728" }],
          ]
          yAxis = { left = { min = 0, label = "ms" } }
          annotations = {
            horizontal = [
              { label = "api-slow alarm", value = 5000, color = "#d62728" },
              { label = "integration timeout", value = 30000, color = "#7f7f7f" },
            ]
          }
        }
      },

      {
        type = "metric", x = 12, y = 9, width = 12, height = 6
        properties = {
          title  = "Lambda: errors, throttles, duration"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            ["AWS/Lambda", "Errors", "FunctionName", aws_lambda_function.api.function_name, { stat = "Sum", label = "errors", color = "#d62728" }],
            [".", "Throttles", ".", ".", { stat = "Sum", label = "throttles", color = "#9467bd" }],
            [".", "Duration", ".", ".", { stat = "p99", label = "duration p99", yAxis = "right", color = "#ff7f0e" }],
          ]
          yAxis = { left = { min = 0, label = "count" }, right = { min = 0, label = "ms" } }
        }
      },

      {
        type = "metric", x = 0, y = 15, width = 8, height = 6
        properties = {
          title  = "RDS disk queue -- all dip instances"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            [{ expression = "SEARCH('{AWS/RDS,DBInstanceIdentifier} MetricName=\"DiskQueueDepth\" dip-', 'Average', 300)", id = "q", region = var.region }],
          ]
          yAxis = { left = { min = 0 } }
          annotations = {
            horizontal = [
              { label = "db-saturated alarm", value = 8, color = "#d62728" },
              { label = "2026-12-18 peak", value = 23.47, color = "#7f7f7f" },
            ]
          }
        }
      },

      {
        type = "metric", x = 8, y = 15, width = 8, height = 6
        properties = {
          title  = "RDS CPU % and burst credits -- all dip instances"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            [{ expression = "SEARCH('{AWS/RDS,DBInstanceIdentifier} MetricName=\"CPUUtilization\" dip-', 'Average', 300)", id = "c", region = var.region }],
            [{ expression = "SEARCH('{AWS/RDS,DBInstanceIdentifier} MetricName=\"CPUCreditBalance\" dip-', 'Average', 300)", id = "b", region = var.region, yAxis = "right" }],
          ]
          yAxis = { left = { min = 0, max = 100, label = "CPU %" }, right = { min = 0, label = "credits" } }
        }
      },

      {
        type = "metric", x = 16, y = 15, width = 8, height = 6
        properties = {
          title  = "RDS free storage (GB) -- all dip instances"
          region = var.region
          view   = "timeSeries"
          period = 300
          metrics = [
            [{ expression = "SEARCH('{AWS/RDS,DBInstanceIdentifier} MetricName=\"FreeStorageSpace\" dip-', 'Minimum', 300)/1073741824", id = "s", region = var.region, label = "free GB" }],
          ]
          yAxis = { left = { min = 0, label = "GB" } }
          annotations = {
            horizontal = [{ label = "db-storage-low alarm", value = 3, color = "#d62728" }]
          }
        }
      },

      {
        type = "metric", x = 0, y = 21, width = 12, height = 6
        properties = {
          title  = "Monthly pipeline"
          region = var.region
          view   = "timeSeries"
          period = 86400
          metrics = [
            ["AWS/States", "ExecutionsSucceeded", "StateMachineArn", aws_sfn_state_machine.pipeline.arn, { stat = "Sum", label = "succeeded", color = "#2ca02c" }],
            [".", "ExecutionsFailed", ".", ".", { stat = "Sum", label = "failed", color = "#d62728" }],
            [".", "ExecutionsTimedOut", ".", ".", { stat = "Sum", label = "timed out", color = "#ff7f0e" }],
            [".", "ExecutionTime", ".", ".", { stat = "Maximum", label = "duration", yAxis = "right", color = "#1f77b4" }],
          ]
          yAxis = { left = { min = 0, label = "executions" }, right = { min = 0, label = "ms" } }
        }
      },

      {
        type = "alarm", x = 12, y = 21, width = 12, height = 6
        properties = {
          title = "Alarm state"
          alarms = [
            aws_cloudwatch_metric_alarm.cloudfront_5xx.arn,
            aws_cloudwatch_metric_alarm.api_5xx.arn,
            aws_cloudwatch_metric_alarm.api_latency.arn,
            aws_cloudwatch_metric_alarm.lambda_errors.arn,
            aws_cloudwatch_metric_alarm.lambda_throttles.arn,
            aws_cloudwatch_metric_alarm.db_storage.arn,
            aws_cloudwatch_metric_alarm.db_queue.arn,
            aws_cloudwatch_metric_alarm.pipeline_failed.arn,
            aws_cloudwatch_metric_alarm.pipeline_timed_out.arn,
          ]
        }
      },
    ]
  })
}
