terraform {
  backend "azurerm" {
    key = "keda.tfstate"
  }

  required_version = ">= 1.10.5"

  required_providers {
    time = {
      source  = "hashicorp/time"
      version = "=0.14.2"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "=6.75.0"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "=3.10.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = "=2.14.0"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "=5.16.0"
    }
    google = {
      source  = "hashicorp/google"
      version = "=8.12.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "=3.9.1"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "=4.4.2"
    }
    kubectl = {
      source  = "alekc/kubectl"
      version = "3.0.4"
    }
    mssql = {
      source  = "betr-io/mssql"
      version = "0.3.1"
    }
    github = {
      source  = "integrations/github"
      version = "=6.13.0"
    }
  }
}

provider "azurerm" {
  features {}
}

