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

# Data & security: raw WORM, Key Vault, PostgreSQL, private endpoints, RBAC.

run "data_account_is_firewalled_and_not_sftp" {
  command = plan

  assert {
    condition     = azurerm_storage_account.data.sftp_enabled != true
    error_message = "The data account (raw/extracted/archive) must not expose SFTP."
  }
  assert {
    condition     = azurerm_storage_account.data.public_network_access == "Enabled" && toset(azurerm_storage_account.data.network_rules[0].ip_rules) == toset([for cidr in var.ops_allowed_cidrs : endswith(cidr, "/32") ? trimsuffix(cidr, "/32") : cidr])
    error_message = "Data account public endpoint must be firewalled to exactly var.ops_allowed_cidrs (/32s as bare IPs, which is the only form the storage firewall accepts) (operator access is the explicit IP allow-list; workloads additionally use the private endpoint)."
  }
  assert {
    condition     = azurerm_storage_account.data.shared_access_key_enabled == false
    error_message = "Disable account keys; downloads use user-delegation SAS."
  }
  assert {
    condition     = contains(["ZRS", "GZRS"], azurerm_storage_account.data.account_replication_type)
    error_message = "Data account must be zone redundant."
  }
  assert {
    condition     = azurerm_storage_account.data.blob_properties[0].versioning_enabled == true && azurerm_storage_account.data.blob_properties[0].delete_retention_policy[0].days >= 7
    error_message = "Enable blob versioning and >=7 days soft delete."
  }
  assert {
    condition     = alltrue([for c in [azurerm_storage_container.raw.name, azurerm_storage_container.extracted.name, azurerm_storage_container.archive.name] : contains(["raw", "extracted", "archive"], c)])
    error_message = "Data account holds raw, extracted and archive containers."
  }
}

run "only_raw_is_worm_and_locked" {
  command = plan

  assert {
    condition     = keys(azurerm_storage_container_immutability_policy.this) == ["raw"]
    error_message = "WORM (Write Once, Read Many) must apply to raw only - never landing/extracted/archive."
  }
  assert {
    condition     = azurerm_storage_container_immutability_policy.this["raw"].immutability_period_in_days == var.raw_retention_days
    error_message = "WORM retention must equal var.raw_retention_days."
  }
  assert {
    condition     = azurerm_storage_container_immutability_policy.this["raw"].locked == true
    error_message = "The raw retention policy must be locked (irreversible)."
  }
}

run "raw_access_is_least_privilege" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.router_raw_writer.role_definition_name == "Storage Blob Data Contributor"
    error_message = "Only the ingest router identity may write to raw."
  }
  assert {
    condition     = azurerm_role_assignment.workers_raw_reader.role_definition_name == "Storage Blob Data Reader"
    error_message = "Parser/unzip/PDF workers get read-only on raw."
  }
  assert {
    condition     = azurerm_role_assignment.api_blob_delegator.role_definition_name == "Storage Blob Delegator"
    error_message = "Ops API needs Blob Delegator to mint user-delegation SAS for downloads."
  }
}

run "key_vault_is_hardened" {
  command = plan

  assert {
    condition     = azurerm_key_vault.main.purge_protection_enabled == true && azurerm_key_vault.main.soft_delete_retention_days >= 30
    error_message = "Purge protection and >=30 days soft delete are required."
  }
  assert {
    condition     = azurerm_key_vault.main.rbac_authorization_enabled == true
    error_message = "Use Azure RBAC, not access policies."
  }
  assert {
    condition     = azurerm_key_vault.main.public_network_access_enabled == false
    error_message = "Key Vault must be private-endpoint only."
  }
}

run "postgres_is_zone_redundant_private_and_entra_auth" {
  command = plan

  assert {
    condition     = azurerm_postgresql_flexible_server.main.high_availability[0].mode == "ZoneRedundant"
    error_message = "PostgreSQL must use zone-redundant HA."
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.main.zone != azurerm_postgresql_flexible_server.main.high_availability[0].standby_availability_zone
    error_message = "Primary and standby must be in different zones."
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.main.public_network_access_enabled == false
    error_message = "PostgreSQL must not be public."
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.main.backup_retention_days >= 14
    error_message = "Keep at least 14 days of PITR backups."
  }
  assert {
    condition     = azurerm_postgresql_flexible_server.main.authentication[0].active_directory_auth_enabled == true && azurerm_postgresql_flexible_server.main.authentication[0].password_auth_enabled == false
    error_message = "Use Entra ID authentication only."
  }
  assert {
    condition     = tonumber(azurerm_postgresql_flexible_server.main.version) >= 15
    error_message = "Use PostgreSQL 15 or newer."
  }
  assert {
    condition     = azurerm_postgresql_flexible_server_configuration.require_secure_transport.value == "on"
    error_message = "TLS must be enforced for database connections."
  }
}

run "paas_services_use_private_endpoints" {
  command = plan

  assert {
    condition     = alltrue([for k in ["data_blob", "servicebus", "keyvault", "openai", "docintel", "acr"] : contains(keys(azurerm_private_endpoint.this), k)])
    error_message = "Missing a private endpoint (need data_blob, servicebus, keyvault, openai, docintel, acr)."
  }
  assert {
    condition     = alltrue([for pe in values(azurerm_private_endpoint.this) : pe.private_service_connection[0].is_manual_connection == false])
    error_message = "Private endpoints must be auto-approved, not manual."
  }
}
