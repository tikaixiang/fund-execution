# Key Vault: pull-partner credentials and any secret the cluster cannot mint
# as a token. Everything else is Workload Identity, so the vault stays small
# and boring - which is the point. RBAC authorization (not access policies), so
# the grants in identity.tf are the whole access story and are auditable in
# one place. Purge protection + soft delete >= 30 days: a deleted partner
# credential must be recoverable, and a purge must not be.
resource "azurerm_key_vault" "main" {
  name                = "kv-${var.workload}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  sku_name  = "standard"
  tenant_id = data.azurerm_client_config.current.tenant_id

  rbac_authorization_enabled       = true
  public_network_access_enabled    = false
  purge_protection_enabled         = true
  soft_delete_retention_days       = 90
  enabled_for_deployment           = false
  enabled_for_disk_encryption      = false
  enabled_for_template_deployment  = false

  network_acls {
    default_action = "Deny"
    bypass         = "AzureServices"
  }

  tags = merge(local.tags, { role = "secrets" })
}
