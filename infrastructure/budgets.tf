# =====================================================================
# Cost guardrails. FIRST thing applied in this account, before anything
# that can cost money exists.
#
# TWO budgets, because with a credit balance one budget cannot answer
# both questions that matter:
#
#   1. "How fast am I burning the credits?"  -- needs GROSS spend, i.e.
#      cost with credits EXCLUDED from the calculation. A net budget
#      reads $0.00 the whole time the credits last and never fires, so
#      the first warning would arrive as a real invoice.
#
#   2. "Have the credits run out?"  -- needs NET spend, i.e. what is
#      actually payable after credits. While credits cover everything
#      this is $0, so the instant it crosses a dollar, the free ride is
#      over. That is the single most useful alert in this account.
#
# AWS Budgets itself is free for the first two budgets per account, which
# is exactly two.
# =====================================================================

locals {
  # Budgets are calendar-month aligned. This only has to be a month
  # boundary at or before now -- it sets where history begins, not when
  # alerting starts, so it never needs updating again.
  budget_start = "2026-12-01_00:00"
}

# --- 1. Gross spend: the credit burn rate ----------------------------
resource "aws_budgets_budget" "gross_monthly" {
  name         = "${var.project}-gross-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  time_period_start = local.budget_start

  cost_types {
    # The whole point: measure usage as if the credits were not there.
    include_credit = false
    include_refund = false
    # Upfront/recurring reservation charges are irrelevant here (nothing
    # is reserved) but left on so a future RI purchase is not invisible.
    include_subscription = true
    use_blended          = false
  }

  # Three notifications, not one. FORECASTED at 80% is the one that gives
  # you time to act -- ACTUAL at 100% tells you it already happened.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}

# --- 2. Net spend: the credits-exhausted tripwire --------------------
resource "aws_budgets_budget" "net_payable" {
  name = "${var.project}-net-payable"

  # $1, not $0: AWS Budgets rejects a zero limit, and sub-dollar rounding
  # noise would otherwise fire this on day one.
  budget_type  = "COST"
  limit_amount = "1"
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  time_period_start = local.budget_start

  cost_types {
    # Credits INCLUDED -- so this reads ~$0.00 for as long as they last.
    include_credit = true
    include_refund = true
    use_blended    = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }
}
