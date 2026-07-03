output "group_id" {
  description = "Full ARM resource ID of the quota group."
  value       = azapi_resource.group.id
}

output "group_name" {
  description = "Name of the quota group."
  value       = azapi_resource.group.name
}

output "enrolled_subscriptions" {
  description = "Subscription IDs enrolled into the group."
  value       = sort(keys(azapi_resource.enroll))
}

output "allocations_applied" {
  description = "Keys of the allocations applied (subscription:location:vm_family)."
  value       = sort(keys(azapi_resource_action.allocate))
}
