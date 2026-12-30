locals {
  # Stage to VM short names, in rollout order. Keep this a literal map of
  # lists of strings: the converge script's list is compared against it.
  vms = {
    dev         = ["dev"]
    qa          = ["qa"]
    "prod-east" = ["prod-east"]
    "prod-west" = ["prod-west"]
  }

  # Short name to position; the position picks the subnet.
  stage_vms = { for i, name in local.vms[var.stage] : name => i }

  # The six cost tags are copied by value from sedemo-infra-iac's common_tags.
  # That map also has a staff contact tag; never copy it, this repo is public.
  tags = {
    demo                = "deploy-anywhere-vm"
    stage               = var.stage
    cost_center         = "sales"
    Team                = "Sales Engineering"
    iac                 = "true"
    critical_until      = "2035-12-31"
    data_classification = "low"
    purpose             = "ARAD - Akuity Reference Architecture Demo"
  }
}
