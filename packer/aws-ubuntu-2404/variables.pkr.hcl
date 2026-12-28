variable "template_name" {
  type        = string
  description = "Name of the resulting AMI, ubuntu-2404-arm64-base-<YYYYMMDDhhmm>."
}

variable "build_timestamp" {
  type        = string
  description = "Build timestamp written to /etc/deploy-anywhere-vm-base."
}

locals {
  # The same keys as local.tags in terraform/aws-stage-vms/locals.tf. The
  # sedemo-infra-iac map also has a staff contact tag; never copy it, this repo
  # is public.
  tags = {
    demo                = "deploy-anywhere-vm"
    stage               = "base"
    cost_center         = "sales"
    Team                = "Sales Engineering"
    iac                 = "true"
    critical_until      = "2035-12-31"
    data_classification = "low"
    purpose             = "ARAD - Akuity Reference Architecture Demo"
  }
}
