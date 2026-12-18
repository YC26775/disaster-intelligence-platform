variable "region" {
  description = "AWS region. us-east-1: cheapest, every service present, and the only region that can issue an ACM certificate for CloudFront."
  type        = string
  default     = "us-east-1"
}

variable "profile" {
  description = "Local AWS CLI profile name. Never a hardcoded key."
  type        = string
  default     = "dip"
}
