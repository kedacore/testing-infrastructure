output "e2e_user_access_key" {
  value = aws_iam_access_key.e2e_test.id
}

output "e2e_user_secret_key" {
  value = aws_iam_access_key.e2e_test.secret
}

output "keda_role_arn" {
  value = aws_iam_role.keda_role.arn
}

output "workload1_role_arn" {
  value = aws_iam_role.workload1_role.arn
}

output "workload2_role_arn" {
  value = aws_iam_role.workload2_role.arn
}

output "workload_external_id_role_arn" {
  value = aws_iam_role.workload_external_id_role.arn
}

output "workload_external_id_value" {
  value     = local.workload_external_id_value
  sensitive = true
}

output "rds_iam_role_arn" {
  value = aws_iam_role.rds_iam_role.arn
}
