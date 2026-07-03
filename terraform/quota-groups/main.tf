terraform {
  required_version = ">= 1.5.0"

  required_providers {
    # AzAPI is the only full-lifecycle IaC path for quota groups today:
    # it covers create, enroll, and allocate. Pin to v2 to avoid v3 drift.
    # The AzureRM provider has no native resource yet
    # (tracking issue: hashicorp/terraform-provider-azurerm#29849).
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
  }
}

provider "azapi" {}

locals {
  mg_id   = "/providers/Microsoft.Management/managementGroups/${var.management_group_id}"
  gq_name = var.group_name
}

# 1. The quota group: a management-group-scoped ARM resource that pools
#    IaaS compute (VM family vCPU) quota across enrolled subscriptions.
resource "azapi_resource" "group" {
  type      = "Microsoft.Quota/groupQuotas@${var.api_version}"
  parent_id = local.mg_id
  name      = local.gq_name

  body = {
    properties = {
      displayName = var.display_name
    }
  }
}

# 2. Enrollment: register each subscription into the group. Enrollment does not
#    move any quota; the group pool starts at 0 and existing subscription limits
#    are unchanged. A subscription can belong to only one quota group at a time.
resource "azapi_resource" "enroll" {
  for_each = toset(var.subscription_ids)

  type      = "Microsoft.Quota/groupQuotas/subscriptions@${var.api_version}"
  parent_id = azapi_resource.group.id
  name      = each.value
  body      = {}
}

# 3. Allocation: transfer quota from the group pool to a subscription, per VM
#    family per region. 'limit' is the NEW absolute per-subscription cap for the
#    family in that region, not a delta. The sum of allocations cannot exceed
#    the group total, so grow the group first if the pool is empty.
#
#    This is a resource action (PATCH), so it runs on every apply and shows no
#    diff. That is expected for quota allocation.
resource "azapi_resource_action" "allocate" {
  for_each = { for a in var.allocations : "${a.subscription_id}:${a.location}:${a.vm_family}" => a }

  type        = "Microsoft.Quota/groupQuotas/resourceProviders/quotaAllocations@${var.api_version}"
  resource_id = "${local.mg_id}/subscriptions/${each.value.subscription_id}/providers/Microsoft.Quota/groupQuotas/${local.gq_name}/resourceProviders/Microsoft.Compute/quotaAllocations/${each.value.location}"
  method      = "PATCH"

  body = {
    properties = {
      value = [
        {
          properties = {
            resourceName = each.value.vm_family
            limit        = each.value.limit
          }
        }
      ]
    }
  }

  depends_on = [azapi_resource.enroll]
}
