output "host" {
  value = aws_db_instance.postgres.address
}

output "database_name" {
  value = aws_db_instance.postgres.db_name
}

output "admin_username" {
  value = random_string.admin_username.result
}

output "admin_password" {
  value     = random_password.admin_password.result
  sensitive = true
}

output "iam_username" {
  value = var.iam_username
}

output "iam_user_connect_arn" {
  value = "arn:aws:rds-db:${split(":", aws_db_instance.postgres.arn)[3]}:${split(":", aws_db_instance.postgres.arn)[4]}:dbuser:${aws_db_instance.postgres.resource_id}/${var.iam_username}"
}
