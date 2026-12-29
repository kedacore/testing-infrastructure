data "github_repository" "repo" {
  full_name = var.repository
}

// GitHub rejects the secrets above the limit with a bare 400 in the middle of the apply, so fail the plan instead.
// The existing ones are listed to also count those added by hand.
data "github_actions_secrets" "existing" {
  name = data.github_repository.repo.name
}

resource "github_actions_secret" "secrets" {
  for_each    = var.secrets
  repository  = data.github_repository.repo.name
  secret_name = each.key
  value       = each.value

  lifecycle {
    precondition {
      condition     = length(setunion(data.github_actions_secrets.existing.secrets[*].name, keys(var.secrets))) <= 100
      error_message = "The repository would exceed the GitHub limit of 100 Actions secrets, including the ones added by hand."
    }
  }
}

resource "github_actions_variable" "variables" {
  for_each      = var.variables
  repository    = data.github_repository.repo.name
  variable_name = each.key
  value         = each.value
}
