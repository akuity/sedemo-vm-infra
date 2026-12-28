output "vm_names" {
  description = "VM short names in this stage, in rollout order."
  value       = local.vms[var.stage]
}
