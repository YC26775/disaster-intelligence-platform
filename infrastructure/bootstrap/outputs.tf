output "state_bucket" {
  description = "Name of the Terraform state bucket."
  value       = aws_s3_bucket.state.id
}

output "backend_hcl" {
  description = <<-DESC
    Paste-ready partial backend config for the root stack. Write it with:
      terraform -chdir=bootstrap output -raw backend_hcl > ../backend.hcl
  DESC
  value       = <<-HCL
    bucket       = "${aws_s3_bucket.state.id}"
    key          = "root/terraform.tfstate"
    region       = "${var.region}"
    profile      = "${var.profile}"
    encrypt      = true
    use_lockfile = true
  HCL
}
