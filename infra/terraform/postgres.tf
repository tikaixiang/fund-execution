# PostgreSQL Flexible Server: file status, partner config, processing state -
# the system the ops UI reads and the AI assistant asks about.
#
# VNet-injected (delegated subnet + private DNS zone), zone-redundant HA with
# the standby pinned to a different zone, Entra-only authentication. Password
# auth is off, which has one sharp edge: with no administrator designated the
# server has nobody who can log in. var.postgres_admin_group is that
# designation, and it must be set before the first apply. The server's own
# Entra service principal is created by Azure outside Terraform; the AD-admin
# resource below is conditional on the group being supplied so a plan without
# it still validates (terraform test runs without it).
# The privatelink.postgres.database.azure.com zone and its VNet link live in
# network.tf (azurerm_private_dns_zone.this["postgres"]) with every other
# private zone. This file only consumes it.

resource "azurerm_postgresql_flexible_server" "main" {
  name                = "pgsql-${var.workload}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  version    = "16"
  sku_name   = "GP_Standard_D2s_v3"
  storage_mb = 131072

  delegated_subnet_id         = azurerm_subnet.postgres.id
  private_dns_zone_id         = azurerm_private_dns_zone.this["postgres"].id
  public_network_access_enabled = false

  zone = "1"

  high_availability {
    mode                      = "ZoneRedundant"
    standby_availability_zone = "2"
  }

  backup_retention_days           = 21
  geo_redundant_backup_enabled    = false
  auto_grow_enabled               = true

  authentication {
    active_directory_auth_enabled = true
    password_auth_enabled         = false
    tenant_id                     = data.azurerm_client_config.current.tenant_id
  }

  create_mode = "Default"

  tags = merge(local.tags, { role = "database" })

  lifecycle {
    ignore_changes = [zone, high_availability[0].standby_availability_zone]
  }
}

resource "azurerm_postgresql_flexible_server_active_directory_administrator" "main" {
  count = var.postgres_admin_group == null ? 0 : 1

  server_name         = azurerm_postgresql_flexible_server.main.name
  resource_group_name = azurerm_resource_group.main.name
  tenant_id           = data.azurerm_client_config.current.tenant_id
  object_id           = var.postgres_admin_group.object_id
  principal_name      = var.postgres_admin_group.display_name
  principal_type      = "Group"
}

resource "azurerm_postgresql_flexible_server_configuration" "require_secure_transport" {
  server_id = azurerm_postgresql_flexible_server.main.id
  name      = "require_secure_transport"
  value     = "on"
}

resource "azurerm_postgresql_flexible_server_database" "main" {
  name      = "meridian"
  server_id = azurerm_postgresql_flexible_server.main.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}
