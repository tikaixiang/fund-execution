# Microsoft Defender for Cloud, subscription scope.
#
# StorageAccounts  - malware scanning + sensitive-data threat detection on
#                    both storage accounts. This is the plan that makes a
#                    poisoned register file visible before a worker parses it.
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
}
