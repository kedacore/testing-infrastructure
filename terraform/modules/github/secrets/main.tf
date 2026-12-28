data "github_repository" "repo" {
  full_name = var.repository
}

resource "github_actions_secret" "secrets" {
  for_each    = var.secrets
  repository  = data.github_repository.repo.name
  secret_name = each.key
  value       = each.value
}

resource "github_actions_variable" "variables" {
  for_each      = var.variables
  repository    = data.github_repository.repo.name
  variable_name = each.key
  value         = each.value
}
