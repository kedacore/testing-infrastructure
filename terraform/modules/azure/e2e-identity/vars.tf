variable "resource_group_name" {
  type        = string
  description = "Resource group where the roles are assigned"
}

variable "unique_project_name" {
  type        = string
  description = "Value to make unique every resource name generated"
}

variable "roles" {
  type        = set(string)
  description = "Built-in roles assigned to the identity on the resource group"
  default = [
    "Azure Kubernetes Service Cluster User Role",
    "Azure Kubernetes Service Contributor Role",
    "Monitoring Reader",
  ]
}

variable "secret_validity_hours" {
  type        = string
  description = "Validity of the client secret, in hours (Go duration). It must be well above the rotation period, which leaves time to approve the apply."
  default     = "4380h" # 6 months
}

variable "secret_rotation_months" {
  type        = number
  description = "How often the client secret is rotated, in months"
  default     = 3
}
