# Microsoft Defender for Cloud, subscription scope.
#
# StorageAccounts  - malware scanning + sensitive-data threat detection on
#                    both storage accounts. On the landing account the scan
#                    result gates the router: only a clean verdict releases
#                    the copy into `raw/` (see messaging.tf scan-results).
# Containers       - runtime protection for the AKS node pools.
# KeyVaults        - anomalous access detection on the vault.
#
# Standard tier on all three (the test contract, and the right default: Free
# is alert-only with no malware scanning). Pricing is per-resource-type at
# subscription level, so this is one map, not one resource per estate.
#
# Deliberately not enabled here: VirtualMachines (there are none - AKS nodes
# are covered by Containers), SqlServers / OpenSourceRelationalDatabases
# (PostgreSQL Flexible Server does not take a Defender plan through this
# resource; its protections are the private teardown above plus audit logs),
# and Arm / CloudPosture. Each of those is a separate cost decision; enabling
# them silently from a workload stack is how a surprise bill appears.
resource "azurerm_security_center_subscription_pricing" "this" {
  for_each = toset(["StorageAccounts", "Containers", "KeyVaults"])

  tier          = "Standard"
  resource_type = each.key
  # DefenderForStorageV2 is the plan whose extensions carry on-upload
  # malware scanning; without the subplan/extension blocks the Standard
  # tier alone does not guarantee scanning is actually switched on.
  subplan = each.key == "StorageAccounts" ? "DefenderForStorageV2" : null

  dynamic "extension" {
    for_each = each.key == "StorageAccounts" ? ["OnUploadMalwareScanning", "SensitiveDataDiscovery"] : []
    content {
      name = extension.value
      additional_extension_properties = extension.value == "OnUploadMalwareScanning" ? {
        CapGBPerMonthPerStorageAccount = "10000"
        BlobScanResultsOptions         = "BlobIndexTags"
      } : {}
    }
  }
}

# Per-account override for the landing account only: send every scan
# result to the scan-results Event Grid topic (messaging.tf). The router
# consumes clean verdicts from there before copying a file into `raw/`;
# malicious verdicts route the blob to `quarantine/` instead (see
# storage_data.tf). The data account keeps the subscription-level
# settings - its blobs are scanned, but no workload gates on those
# results (workers read `raw/` originals that were already cleared in
# landing, and `extracted/` children are reproducible derivatives).
resource "azurerm_security_center_storage_defender" "landing" {
  storage_account_id = azurerm_storage_account.landing.id

  override_subscription_settings_enabled       = true
  malware_scanning_on_upload_enabled           = true
  malware_scanning_on_upload_cap_gb_per_month  = 10000
  scan_results_event_grid_topic_id             = azurerm_eventgrid_topic.scan_results.id
  sensitive_data_discovery_enabled             = true
}
