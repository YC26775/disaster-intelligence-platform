provider "aws" {
  region  = var.region
  profile = var.profile

  # Every resource carries these. Without Project, the Cost Explorer
  # breakdown for this project is indistinguishable from anything else in
  # the account -- and a cost breakdown is a deliverable here, not a nicety.
  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
    }
  }
}
