variable "identity_providers" {
  type        = list(any)
  description = "Collection of OIDCs to create assignements"
}

variable "tags" {
  type        = map(any)
  description = "Tags to apply on every resource"
}
variable "rds_iam_user_connect_arn" {
  type        = string
  description = "`rds-db:connect` ARN of the database user that the RDS IAM role may log in as"
}
