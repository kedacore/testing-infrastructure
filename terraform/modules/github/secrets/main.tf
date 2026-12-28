data "github_repository" "repo" {
  full_name = var.repository
}

resource "github_actions_secret" "secrets" {
  for_each    = var.secrets
  repository  = data.github_repository.repo.name
  secret_name = each.key
  value       = each.value
}
