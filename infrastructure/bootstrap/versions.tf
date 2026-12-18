# Bootstrap uses LOCAL state, deliberately. It creates the bucket that
# every other stack stores its state in, so it cannot store its own state
# there -- the bucket does not exist when this runs. Chicken and egg,
# resolved by keeping this one tiny and checking its state file into git
# (it contains no secrets: a bucket name and an account id).
terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile

  default_tags {
    tags = {
      Project   = "disaster-intelligence-platform"
      ManagedBy = "terraform"
      Stack     = "bootstrap"
    }
  }
}
