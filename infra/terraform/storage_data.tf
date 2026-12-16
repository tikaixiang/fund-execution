# Internal system of record for partner data.
#
# No HNS and no SFTP, which is what makes versioning, change feed and container
# level immutability available. No account keys. Two paths in: the private
# endpoint (`.this["data_blob"]` in network.tf) for in-VNet workloads, and the
# public endpoint firewalled to var.ops_allowed_cidrs for operator browsers
# outside the VNet. Partner IPs never appear here.
resource "azurerm_storage_account" "data" {
  name                = local.data_account_name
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

  public_network_access = var.data_public_network_access

  infrastructure_encryption_enabled = true

  # Downloads use user-delegation SAS minted by the API identity, and
  # workloads authenticate with Workload Identity. A shared key would bypass
  # every RBAC grant in identity.tf, so it stays off.
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true

  is_hns_enabled = false
  sftp_enabled   = false

  # The public endpoint is enabled but firewalled: the only admitted source
  # range is var.ops_allowed_cidrs (the corporate VPN egress - the same list
  # as the WAF allow-list and the Conditional Access trusted location).
  # Partners never appear here. Workloads inside the VNet additionally reach
  # the account over the private endpoint, which needs no allow-list entry.
  # Identity is still Entra RBAC / user-delegation SAS throughout; the IP rule
  # is the network condition, not an authentication mechanism.
  network_rules {
    default_action = var.storage_firewall_default_action
    bypass         = ["AzureServices"]
    ip_rules       = local.ops_storage_ip_rules
  }

  blob_properties {
    versioning_enabled            = true
    change_feed_enabled           = true
    change_feed_retention_in_days = 90

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  tags = merge(local.tags, { role = "data" })
}

# The pipeline contract, as individually addressed resources so the role
# assignments in identity.tf and ops_access.tf can scope to one container
# without an index expression:
#
#   raw        - originals exactly as received; WORM-locked below.
#   quarantine - blobs Defender for Storage flagged malicious on landing.
#                Deliberately NOT WORM (a locked malicious original would
#                be trapped for the full retention period) and short-lived
#                (lifecycle.tf expires it) - investigation holding, not a
#                system of record. No workload reads it; see identity.tf.
#   extracted  - unzip / parse / PDF output. Reproducible from `raw`.
#   archive   - long-term copies parked by the application, then tiered to the
#               Archive tier by lifecycle.tf. Lifecycle rules cannot move
#               blobs between containers, so populating this container is an
#               application copy; no identity is granted for it yet.
resource "azurerm_storage_container" "raw" {
  name                  = "raw"
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"

  depends_on = [azurerm_private_endpoint.this]
}

resource "azurerm_storage_container" "quarantine" {
  name                  = "quarantine"
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"

  depends_on = [azurerm_private_endpoint.this]
}

resource "azurerm_storage_container" "extracted" {
  name                  = "extracted"
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"

  depends_on = [azurerm_private_endpoint.this]
}

# Event Grid dead-letter destination (see messaging.tf): undeliverable
# BlobCreated events land here as blobs instead of vanishing after the
# subscription's retry TTL. Written only by the Event Grid system topic's
# managed identity; no workload identity is granted on it.
resource "azurerm_storage_container" "deadletter" {
  name                  = "deadletter"
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"

  depends_on = [azurerm_private_endpoint.this]
}

resource "azurerm_storage_container" "archive" {
  name                  = "archive"
  storage_account_id    = azurerm_storage_account.data.id
  container_access_type = "private"

  depends_on = [azurerm_private_endpoint.this]
}

# Container-level immutability on `raw` only: originals can be created and read
# but not modified or deleted for the retention period. This account is
# flat-namespace, so this is fully supported. Locked in prod (the only
# environment deployed) - once locked, retention can only increase and
# neither container nor account can be deleted until it expires. Apply first
# with -var 'environment=dev' to create unlocked, then re-apply to lock.
#
# Note: azurerm 5.16 does not expose immutableStorageWithVersioning, so
# per-blob version-level immutability is not configurable from Terraform yet.
resource "azurerm_storage_container_immutability_policy" "this" {
  for_each = toset(["raw"])

  storage_container_resource_manager_id = azurerm_storage_container.raw.id
  immutability_period_in_days           = var.raw_retention_days
  locked                                = var.environment == "prod"
}
