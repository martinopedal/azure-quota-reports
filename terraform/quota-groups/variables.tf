variable "management_group_id" {
  description = "Management group ID that owns the quota group."
  type        = string
}

variable "group_name" {
  description = "Quota group resource name (ARM resource name, no spaces)."
  type        = string
}

variable "display_name" {
  description = "Friendly display name for the quota group."
  type        = string
  default     = "Quota group"
}

variable "subscription_ids" {
  description = "Subscription IDs to enroll into the group. The pool starts at 0; enrollment does not move quota."
  type        = list(string)
  default     = []
}

variable "allocations" {
  description = <<-EOT
    Per-subscription allocations to apply. Each entry sets the NEW absolute
    per-subscription cap (limit) for a VM family in a region. The subscription
    must be listed in subscription_ids. Discover VM family names with:
      az vm list-usage --location <region> --query "[].name.value" -o tsv
  EOT
  type = list(object({
    subscription_id = string
    location        = string
    vm_family       = string
    limit           = number
  }))
  default = []
}

variable "api_version" {
  description = "Microsoft.Quota API version."
  type        = string
  default     = "2025-09-01"
}
