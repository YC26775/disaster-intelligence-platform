provider "aws" {
  region = var.region
  # null, not "", when unset: CI assumes a role via OIDC and has no named
  # profile at all, and the provider reads "" as a profile by that name.
  profile = var.profile != "" ? var.profile : null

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
