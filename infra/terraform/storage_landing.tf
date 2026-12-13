# Partner-facing landing zone.
#
# This account exists only to receive files over SFTP and hand them to the
# ingest router. It is deliberately "dumb": HNS + SFTP, no versioning, short
# soft-delete window, purged once the copy to the data account is confirmed.
resource "azurerm_storage_account" "landing" {
  name                = local.landing_account_name
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  account_kind             = "StorageV2"
  account_tier             = "Standard"
  account_replication_type = "ZRS"
  access_tier              = "Hot"

  https_traffic_only_enabled       = true
  min_tls_version                  = "TLS1_2"
  allow_nested_items_to_be_public  = false
  cross_tenant_replication_enabled = false

  public_network_access = var.landing_public_network_access

  infrastructure_encryption_enabled = true

  # No account keys anywhere in this stack. SFTP local users authenticate with
  # SSH keys, workloads with Workload Identity, Event Grid with its own managed
  # identity and operators with Entra ID. A shared key would be the one
  # credential that bypasses every one of those controls.
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true

  # SFTP for Azure Blob Storage requires a hierarchical namespace. HNS cannot be
  # turned off later, and SFTP must be disabled before the replication type can
  # ever be changed.
  is_hns_enabled     = true
  sftp_enabled       = true
  local_user_enabled = true

  network_rules {
    default_action = var.storage_firewall_default_action
    bypass         = ["AzureServices"]

    # Push partners' IPs plus the ops egress allow-list (var.ops_allowed_cidrs,
    # via local.landing_ip_rules). Pull partners never connect inbound.
    ip_rules = local.landing_ip_rules
  }

  # Blob versioning, change feed and version-level WORM are not supported on
  # accounts with HNS or SFTP enabled, so only soft delete is configured here.
  # Nothing in this account is expected to be recoverable - `raw` in the data
  # account is the system of record.
  blob_properties {
    delete_retention_policy {
      days = 7
    }

    container_delete_retention_policy {
      days = 7
    }
  }

  tags = merge(local.tags, { role = "landing" })
}

# One container per partner, named `landing-<slug>`. The container, not a
# home-directory prefix, is the isolation boundary: a local user's permission
# scope is per container and SFTP cannot traverse between containers on a
# single connection.
resource "azurerm_storage_container" "landing" {
  for_each = local.landing_containers

  name                  = each.value
  storage_account_id    = azurerm_storage_account.landing.id
  container_access_type = "private"

  # Container provisioning goes through the blob data plane. The public
  # endpoint is firewalled, so Terraform reaches it over the private endpoint
  # from inside the VNet, or from an allow-listed ops egress IP.
  depends_on = [azurerm_private_endpoint.this]
}
