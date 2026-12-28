variable "secrets" {
  type        = map(string)
  description = "Secrets to create in GH, as a map of secret name to value"
}

variable "variables" {
  type        = map(string)
  description = "Non-sensitive values to create in GH as Actions variables, as a map of name to value"
}

variable "repository" {
  type        = string
  description = "Repository where secrets will be created/updated"
}