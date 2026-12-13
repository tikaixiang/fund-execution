# Resource group for the whole stack. The CAF abbreviation is `rg`, and the
# suffix is the workload token, so this tracks `var.workload` rather than a
# hand-written name.
#
# A resource group cannot be renamed in place: changing the name replaces the
# group that contains everything. If a group already exists in Azure under an
# older name, import it into state or delete it by hand before applying.
# Current tenant/subscription context, used for the Entra tenant ID on AKS,
# Key Vault and PostgreSQL.
data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "main" {
  name     = "rg-${var.workload}"
  location = var.location

  tags = local.tags
}
