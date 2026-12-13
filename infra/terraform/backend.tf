terraform {
  backend "local" {
    path          = "terraform.tfstate"
  }

  # backend "azurerm" {
  #   resource_group_name  = "<rg_name>"
  #   storage_account_name = "<storage_account_name>"
  #   container_name       = "tfstate"
  #   key                  = "terraform.tfstate"
  # }
}
