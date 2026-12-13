# Container registry for the ingestion images.
#
# Premium, not Basic: zone redundancy and private link are Premium-only, and both
# are required here - the cluster has no public egress to Docker Hub and no public
# endpoint of any kind should be able to push to the registry.
resource "azurerm_container_registry" "main" {
  name                = "cr${var.workload}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  sku           = "Premium"
  admin_enabled = false

  # No public endpoint. The only way in is the private endpoint in `network.tf`,
  # which AKS reaches from `snet-aks` and CI reaches from inside the VNet.
  public_network_access_enabled = false
  zone_redundancy_enabled       = true

  export_policy_enabled = false
  # azurerm 5.16 removed `trust_policy_enabled` (ACR content trust is
  # deprecated by Azure); image signing, if wanted, is a policy/cosign
  # concern, not a registry toggle.

  tags = merge(local.tags, { role = "registry" })
}

# The kubelet identity is the principal that pulls layers on the node, so the
# grant goes there rather than to the control plane identity. Scope is the
# registry itself, and `AcrPull` is the narrowest role that allows a pull.
resource "azurerm_role_assignment" "aks_acr_pull" {
  scope                = azurerm_container_registry.main.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.kubelet.principal_id
}
