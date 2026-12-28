variable "name" {
  type        = string
  description = "Name of the RDS instance and prefix of its network resources"
  default     = "keda-e2e-postgres"
}

variable "database_name" {
  type        = string
  description = "Database name to create inside the instance"
  default     = "test_db"
}

variable "iam_username" {
  type        = string
  description = "Database user that the e2e tests create and that KEDA logs in as with IAM authentication"
  default     = "keda_iam"
}

variable "instance_class" {
  type        = string
  description = "Instance class of the RDS instance"
  default     = "db.t4g.micro"
}

variable "engine_version" {
  type        = string
  description = "Major PostgreSQL version, RDS picks the minor version"
  default     = "17"
}

variable "vpc_cidr" {
  type        = string
  description = "CIDR of the VPC that holds the RDS instance"
  default     = "10.42.0.0/16"
}

variable "tags" {
  type        = map(any)
  description = "Tags to apply on every resource"
}
