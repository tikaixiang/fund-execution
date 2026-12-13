# AKS cluster for the ingestion and extraction workloads.
#
# The shape follows from the requirements rather than from a default template:
#
#   * Private API server, no local accounts, Entra ID + Azure RBAC. The public
#     FQDN exists only so operators can use kubectl from the allow-listed
#     corporate egress (api_server_access_profile below) - the same IP list
#     that guards storage and the UI. In-VNet traffic uses the private endpoint.
#   * Zones 1-3 on both pools. A zone failure should cost capacity, not the
#     service.
#   * Egress through the NAT gateway (`userAssignedNATGateway`), because pull
#     partners allow-list the single static IP in `pip-meridian-nat`.
#   * OIDC issuer and Workload Identity, so the three identities in `identity.tf`
#     are assumed by service accounts rather than by pods holding a secret.
#   * KEDA, because the unit of work is queue depth: 12 partners can deliver at
#     once, and the workers must scale from idle without a node per partner.
#
# The cluster is standalone: it uses a user-assigned control plane identity and a
# separate kubelet identity, so neither is the implicit identity that AKS would
# otherwise create and that nobody can see in the plan.

resource "azurerm_user_assigned_identity" "aks" {
  name                = "id-${var.workload}-aks"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = "aks" })
}

# The kubelet identity is what actually pulls images and reads Key Vault from the
# node. It is deliberately separate from the control plane identity: a permission
# mistake on one does not hand the other the same rights.
resource "azurerm_user_assigned_identity" "kubelet" {
  name                = "id-${var.workload}-kubelet"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = "aks" })
}

# The API server's private DNS zone is created here rather than left to AKS
# ("System"), so the zone can be linked to the VNet and granted to the control
# plane identity explicitly. With "System" the zone appears in a node resource
# group that this configuration does not manage, and the permission grant becomes
# invisible.
resource "azurerm_private_dns_zone" "aks" {
  name                = "privatelink.${var.location}.azmk8s.io"
  resource_group_name = azurerm_resource_group.main.name

  tags = merge(local.tags, { role = "network" })
}

resource "azurerm_private_dns_zone_virtual_network_link" "aks" {
  name                = "link-aks-${azurerm_virtual_network.this.name}"
  private_dns_zone_id = azurerm_private_dns_zone.aks.id
  virtual_network_id  = azurerm_virtual_network.this.id

  tags = merge(local.tags, { role = "network" })
}

# AKS attaches the cluster to `snet-aks` and writes the API server record into the
# zone above. Both are operations on resources that live outside the cluster, so
# the control plane identity needs the rights to perform them.
resource "azurerm_role_assignment" "aks_network" {
  scope                = azurerm_virtual_network.this.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

resource "azurerm_role_assignment" "aks_private_dns" {
  scope                = azurerm_private_dns_zone.aks.id
  role_definition_name = "Private DNS Zone Contributor"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

# AKS attaches the kubelet identity to the node scale set on the cluster's
# behalf, so the control plane identity needs to be allowed to assign it. Without
# this the cluster creates but every node fails to join.
resource "azurerm_role_assignment" "aks_kubelet_operator" {
  scope                = azurerm_user_assigned_identity.kubelet.id
  role_definition_name = "Managed Identity Operator"
  principal_id         = azurerm_user_assigned_identity.aks.principal_id
}

resource "azurerm_kubernetes_cluster" "main" {
  name                = "aks-${var.workload}"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  dns_prefix          = var.workload

  # Standard, not Free: the Free tier has no financially backed uptime SLA and
  # no support for some add-ons. This is the system of record for fund data.
  sku_tier = "Standard"

  # Private API server: in-VNet traffic uses the private endpoint. The public
  # FQDN is enabled solely for operator kubectl access, restricted by
  # api_server_access_profile to var.ops_allowed_cidrs - the same explicit IP
  # list as the storage firewalls and the WAF. Combined with no local accounts
  # and Azure RBAC, there is still no static credential to brute-force: the
  # FQDN resolves publicly, but only allow-listed sources can connect, and
  # every connection then requires Entra authentication.
  private_cluster_enabled             = true
  private_cluster_public_fqdn_enabled = true
  private_dns_zone_id                 = azurerm_private_dns_zone.aks.id
  local_account_disabled              = true

  api_server_access_profile {
    authorized_ip_ranges = var.ops_allowed_cidrs
  }

  # Workload Identity: the OIDC issuer is what `azurerm_federated_identity_
  # credential` trusts in `identity.tf`.
  oidc_issuer_enabled       = true
  workload_identity_enabled = true

  # Patch-level node image upgrades are applied automatically; the Kubernetes
  # version itself is deliberately not on an auto-upgrade channel, because a
  # control-plane upgrade during a partner delivery window is not something that
  # should happen unattended.
  node_os_upgrade_channel = "NodeImage"

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.aks.id]
  }

  kubelet_identity {
    client_id                 = azurerm_user_assigned_identity.kubelet.client_id
    object_id                 = azurerm_user_assigned_identity.kubelet.principal_id
    user_assigned_identity_id = azurerm_user_assigned_identity.kubelet.id
  }

  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    # Required in practice: the 5.16 schema demands one of tenant_id /
    # admin_group_object_ids once this block exists. Under `terraform test`
    # the mock generates a non-UUID tenant_id, so the test files pin a valid
    # UUID via override_data (mock only; real applies read the live tenant).
    tenant_id = data.azurerm_client_config.current.tenant_id
  }

  default_node_pool {
    name                 = "system"
    vm_size              = var.aks_system_node_vm_size
    vnet_subnet_id       = azurerm_subnet.aks.id
    zones                = ["1", "2", "3"]
    auto_scaling_enabled = true
    min_count            = 3
    max_count            = 6

    node_labels = {
      "meridian.io/pool" = "system"
    }
  }

  network_profile {
    network_plugin    = "azure"
    network_policy    = "azure"
    outbound_type     = "userAssignedNATGateway"
    load_balancer_sku = "standard"

    # Service addresses only; pods are addressed out of `snet-aks` by Azure CNI.
    # These ranges must not overlap the VNet (10.20.0.0/16).
    service_cidr   = var.aks_service_cidr
    dns_service_ip = var.aks_dns_service_ip
  }

  # KEDA is an add-on rather than a Helm chart so it is versioned with the
  # cluster and upgraded with it.
  workload_autoscaler_profile {
    keda_enabled = true
  }

  # The Key Vault CSI driver mounts secrets as files, so application pods never
  # carry a connection string and rotation does not need a redeploy. The vault
  # is keyvault.tf; its grants are in identity.tf.
  key_vault_secrets_provider {
    secret_rotation_enabled  = true
    secret_rotation_interval = "2m"
  }

  # Required by azurerm 5.16. Manual: both pools below are declared explicitly,
  # so AKS must not auto-provision a default pool of its own.
  node_provisioning_profile {
    mode = "Manual"
  }

  tags = merge(local.tags, { role = "aks" })
}

# The worker pool is separate from the system pool for two reasons: KEDA-scaled
# batch pods must not compete with CoreDNS and the other add-ons for capacity, and
# the system pool can stay small and stable while the workers grow to 12 nodes
# when every partner delivers at once.
resource "azurerm_kubernetes_cluster_node_pool" "workers" {
  name                  = "workers"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.main.id
  vm_size               = var.aks_worker_node_vm_size
  vnet_subnet_id        = azurerm_subnet.aks.id
  mode                  = "User"
  zones                 = ["1", "2", "3"]

  auto_scaling_enabled = true
  min_count            = 3
  max_count            = 12

  os_disk_size_gb = 100

  node_labels = {
    "meridian.io/pool" = "workers"
  }

  tags = merge(local.tags, { role = "aks" })
}
