terraform {
  required_version = ">= 1.10.5"

  required_providers {
    azapi = {
      source  = "Azure/azapi"
      version = "=2.14.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "=4.81.0"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "2.1.3"
    }
  }
}
