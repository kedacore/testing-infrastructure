terraform {
  required_version = ">= 1.10.5"

  required_providers {
    azuread = {
      source  = "hashicorp/azuread"
      version = "=3.10.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "=5.16.0"
    }
  }
}
