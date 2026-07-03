# Quota groups (Terraform, AzAPI)

Creates an Azure quota group and manages its full lifecycle: create the group,
enroll subscriptions, and allocate quota per VM family per region.

A quota group (`Microsoft.Quota/groupQuotas`) is a management-group-scoped ARM
resource that pools IaaS compute (VM family vCPU) quota across enrolled
subscriptions. Headroom moves between subscriptions with a `PATCH`, so you raise
a Microsoft capacity-review increase request only for the group total, not for
each subscription.

To read quota, usage, regional enablement, and availability zone mappings, use
[`scripts/Get-AzureQuotas.ps1`](../../scripts/Get-AzureQuotas.ps1). To set groups
up imperatively from the CLI instead of Terraform, use
[`scripts/New-AzureQuotaGroup.ps1`](../../scripts/New-AzureQuotaGroup.ps1).

## Why AzAPI

AzAPI is the only full-lifecycle IaC path today. It covers create, enroll, and
allocate. The AzureRM provider has no native resource yet (tracking issue
`hashicorp/terraform-provider-azurerm#29849`). Bicep can create the group but
not enroll or allocate. Pin AzAPI to `~> 2.0` to avoid v3 drift.

## Scope and rules

- IaaS compute only (VM family vCPUs). Network and storage are not in scope.
- A subscription belongs to one quota group at a time.
- On enrollment the group pool starts at 0. Existing subscription limits are unchanged.
- An allocation `limit` is the new absolute per-subscription cap for a family in a region, not a delta. The sum of allocations cannot exceed the group total. If the pool is empty, grow the group total first through a capacity-review request.
- `azapi_resource_action.allocate` is a `PATCH`, so it runs on every `apply` and shows no diff. This is expected.

## Required RBAC

- `GroupQuota Request Operator` on the management group
- `Quota Request Operator` on each subscription
- `Reader` on each subscription, for portal visibility

## Prerequisites

Register the providers once. Terraform does not do this for you.

```bash
az provider register --namespace Microsoft.Quota --wait
az provider register --namespace Microsoft.Compute --wait
```

## Usage

```bash
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars: management_group_id, group_name, subscription_ids, allocations
terraform init
terraform plan
terraform apply
```

Discover valid VM family names for a region:

```bash
az vm list-usage --location norwayeast --query "[].name.value" -o tsv
```

Import an existing group:

```bash
terraform import azapi_resource.group \
  "/providers/Microsoft.Management/managementGroups/<mgId>/providers/Microsoft.Quota/groupQuotas/<groupName>"
```

## Requirements

| Name | Version |
|---|---|
| terraform | >= 1.5.0 |
| azapi | ~> 2.0 |

## Providers

| Name | Version |
|---|---|
| azapi | ~> 2.0 |

## Resources

| Name | Type | Purpose |
|---|---|---|
| `azapi_resource.group` | `Microsoft.Quota/groupQuotas` | The quota group |
| `azapi_resource.enroll` | `Microsoft.Quota/groupQuotas/subscriptions` | Subscription enrollment (one per subscription) |
| `azapi_resource_action.allocate` | `Microsoft.Quota/groupQuotas/resourceProviders/quotaAllocations` | Per-subscription allocation via PATCH |

## Inputs

| Name | Description | Type | Default | Required |
|---|---|---|---|:---:|
| `management_group_id` | Management group ID that owns the quota group. | `string` | n/a | yes |
| `group_name` | Quota group resource name (ARM resource name, no spaces). | `string` | n/a | yes |
| `display_name` | Friendly display name for the quota group. | `string` | `"Quota group"` | no |
| `subscription_ids` | Subscription IDs to enroll. The pool starts at 0; enrollment does not move quota. | `list(string)` | `[]` | no |
| `allocations` | Per-subscription allocations to apply. Each entry sets the new absolute cap (`limit`) for a `vm_family` in a `location` for a `subscription_id`. | `list(object)` | `[]` | no |
| `api_version` | Microsoft.Quota API version. | `string` | `"2025-09-01"` | no |

The `allocations` object shape:

```hcl
allocations = [
  {
    subscription_id = "00000000-0000-0000-0000-000000000001"
    location        = "norwayeast"
    vm_family       = "standardDDv4Family"
    limit           = 40
  },
]
```

## Outputs

| Name | Description |
|---|---|
| `group_id` | Full ARM resource ID of the quota group. |
| `group_name` | Name of the quota group. |
| `enrolled_subscriptions` | Subscription IDs enrolled into the group. |
| `allocations_applied` | Keys of the allocations applied (`subscription:location:vm_family`). |

## Files

| File | Purpose |
|---|---|
| `main.tf` | Provider config, group, enrollment, allocation |
| `variables.tf` | Inputs |
| `outputs.tf` | Outputs |
| `terraform.tfvars.example` | Copyable example configuration |

## References

- [Azure quota groups](https://learn.microsoft.com/azure/quotas/quota-groups)
- [Create quota groups](https://learn.microsoft.com/azure/quotas/create-quota-groups)
- [AzAPI provider](https://registry.terraform.io/providers/Azure/azapi)
- [groupQuotas resource schema](https://learn.microsoft.com/azure/templates/microsoft.quota/groupquotas)
