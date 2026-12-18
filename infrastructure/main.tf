# Root stack. Currently holds the cost guardrails only -- deliberately,
# so `terraform apply` is proven to work in this account before anything
# billable is added to it.
data "aws_caller_identity" "current" {}
