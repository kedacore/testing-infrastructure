variable "secrets" {
  type        = map(string)
  description = "Secrets to create in GH, as a map of secret name to value"
}

variable "repository" {
  type        = string
  description = "Repository where secrets will be created/updated"
}