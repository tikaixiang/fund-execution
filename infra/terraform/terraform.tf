terraform {
  required_version = "~> 1.17.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~>5.16"
    }
    azuread = {
      source  = "hashicorp/azuread"
      version = "~>3.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~>3.7"
    }
  }
}

provider "azurerm" {
  features {}

  # Every storage account here has shared_access_key_enabled = false, so the
  # provider cannot create containers with an account key. It must use Entra
  # ID instead - which means the identity running Terraform needs Storage Blob
  # Data Contributor on the landing and data accounts before the first apply
  # that creates containers. Grant it explicitly; do not re-enable shared keys.
  storage_use_azuread = true
}

# Tenant-level objects: the Conditional Access named location and policy that
# gate the ops UI, and the Entra group lookups behind them. These live in Graph,
# not in the subscription, which is why they use a second provider.
provider "azuread" {}
