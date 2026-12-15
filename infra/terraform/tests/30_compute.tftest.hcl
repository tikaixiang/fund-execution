# Meridian infrastructure tests - Terraform >= 1.7 (mock_provider), hashicorp/azurerm ~> 5.16
# (the provider constraint lives in the module's versions.tf; see ../versions.tf)
# Run from the module root:  terraform init -backend=false && terraform test
mock_provider "azurerm" {}
mock_provider "azuread" {}

# The mocked client_config source generates a random non-UUID string for
# tenant_id, which Key Vault and PostgreSQL validators reject at plan time.
# Pin a valid (all-zero) UUID for the mock only; real applies read the live
# tenant from Azure.
override_data {
  target = data.azurerm_client_config.current
  values = {
    tenant_id = "00000000-0000-0000-0000-000000000000"
  }
}

variables {
  location           = "westeurope"
  ops_allowed_cidrs  = ["203.0.113.0/24", "198.51.100.10/32"]
  raw_retention_days = 2555 # 7 years

  # 12 partners: 8 push (SFTP upload to us), 4 pull (we collect via SFTP / API)
  partners = {
    for i in range(1, 13) : format("partner%02d", i) => {
      delivery       = i <= 8 ? "push" : "pull"
      allowed_ips    = ["192.0.2.${i}"]
      ssh_public_key = i <= 8 ? element([
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJQNDfFITgE6GfQBilQns4kWqACqujIXT+Zp+Lb5Fvp2",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAWn+42noYde9TtlIY76DMkhyFJMa10sO1nhMsI1/oKl",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMGfoX4NugKCnLHUkK4Eyspz5AyRs36vaL4v04ao6KVM",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKmJXNbdD4q5IhPWrGOAZKNtWB9UdWsBsUj46OIZvm+A",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICZCrPIFjSIyVjgXO+5T0mrDc0j3+UROmdQVpV0do5Pe",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIdtyLlg/rn1Et/eKWBvCwBHfShVsXFxovHpf3do0YMq",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkkKmQ0hxXSyfI2FI0wlEWUcGXE/MMsmKxL1oo4+U2M"
      ], i - 1) : null
      pull = i > 8 ? {
        protocol          = i == 9 ? "api" : "sftp"
        host              = "vendor${i}.example.com"
        schedule          = "0 6 * * *"
        destination_cidrs = ["192.0.2.${i}"]
      } : null
    }
  }
}

# AKS, worker node pool, registry.

run "aks_is_private_zonal_and_workload_identity_ready" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.main.private_cluster_enabled == true
    error_message = "AKS API server must be private."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.private_cluster_public_fqdn_enabled == true && toset(azurerm_kubernetes_cluster.main.api_server_access_profile[0].authorized_ip_ranges) == toset(var.ops_allowed_cidrs)
    error_message = "Operator kubectl access must go through the public FQDN restricted to exactly var.ops_allowed_cidrs - the same IP list as the storage firewalls and the WAF."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.sku_tier == "Standard"
    error_message = "Use the Standard tier (uptime SLA)."
  }
  assert {
    condition     = toset(azurerm_kubernetes_cluster.main.default_node_pool[0].zones) == toset(["1", "2", "3"])
    error_message = "System node pool must span zones 1-3."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.default_node_pool[0].auto_scaling_enabled == true && azurerm_kubernetes_cluster.main.default_node_pool[0].min_count >= 3
    error_message = "System pool: autoscaling with at least 3 nodes (one per zone)."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.oidc_issuer_enabled == true && azurerm_kubernetes_cluster.main.workload_identity_enabled == true
    error_message = "OIDC issuer and Workload Identity are required (no secrets in pods)."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.local_account_disabled == true && azurerm_kubernetes_cluster.main.azure_active_directory_role_based_access_control[0].azure_rbac_enabled == true
    error_message = "Disable local accounts; use Entra ID + Azure RBAC for Kubernetes."
  }
  assert {
    condition     = alltrue([for key in ["router", "extractor", "failure-handler", "api", "assistant"] : azurerm_user_assigned_identity.workload[key].name == "id-${var.workload}-${key}"])
    error_message = "Workload identity names must be id-<workload>-<key>: PostgreSQL Entra role names (and POSTGRES_USER) use the full managed identity name, not the short key."
  }
}

run "aks_has_keda_and_key_vault_csi" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.main.workload_autoscaler_profile[0].keda_enabled == true
    error_message = "KEDA add-on must be enabled to scale queue workers."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.key_vault_secrets_provider[0].secret_rotation_enabled == true
    error_message = "Key Vault CSI driver with secret rotation is required."
  }
}

run "aks_networking_uses_nat_gateway_and_network_policy" {
  command = plan

  assert {
    condition     = azurerm_kubernetes_cluster.main.network_profile[0].outbound_type == "userAssignedNATGateway"
    error_message = "Egress must go through the NAT gateway so pull jobs use the static IP."
  }
  assert {
    condition     = azurerm_kubernetes_cluster.main.network_profile[0].network_plugin == "azure"
    error_message = "Use Azure CNI."
  }
  assert {
    condition     = contains(["azure", "cilium", "calico"], azurerm_kubernetes_cluster.main.network_profile[0].network_policy)
    error_message = "A NetworkPolicy engine must be enabled."
  }
}

run "worker_node_pool_is_zonal_and_autoscaled" {
  command = plan

  assert {
    condition     = toset(azurerm_kubernetes_cluster_node_pool.workers.zones) == toset(["1", "2", "3"])
    error_message = "Worker pool must span zones 1-3."
  }
  assert {
    condition     = azurerm_kubernetes_cluster_node_pool.workers.auto_scaling_enabled == true
    error_message = "Worker pool must autoscale (KEDA scales pods, cluster autoscaler scales nodes)."
  }
}

run "container_registry_is_private_and_zone_redundant" {
  command = plan

  assert {
    condition     = azurerm_container_registry.main.sku == "Premium"
    error_message = "Premium SKU needed for private link and zone redundancy."
  }
  assert {
    condition     = azurerm_container_registry.main.public_network_access_enabled == false && azurerm_container_registry.main.admin_enabled == false
    error_message = "ACR must be private with the admin user disabled."
  }
  assert {
    condition     = azurerm_container_registry.main.zone_redundancy_enabled == true
    error_message = "ACR must be zone redundant."
  }
}
