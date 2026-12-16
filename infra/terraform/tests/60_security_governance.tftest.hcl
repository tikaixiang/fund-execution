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

# Subscription-level security plans and tagging.

run "defender_plans_are_standard" {
  command = plan

  assert {
    condition     = alltrue([for k in ["StorageAccounts", "Containers", "KeyVaults"] : contains(keys(azurerm_security_center_subscription_pricing.this), k)])
    error_message = "Enable Defender for Storage (malware scanning), Containers and Key Vault."
  }
  assert {
    condition     = alltrue([for p in values(azurerm_security_center_subscription_pricing.this) : p.tier == "Standard"])
    error_message = "Defender plans must be on the Standard tier."
  }
  assert {
    condition     = azurerm_security_center_subscription_pricing.this["StorageAccounts"].subplan == "DefenderForStorageV2" && contains([for e in azurerm_security_center_subscription_pricing.this["StorageAccounts"].extension : e.name], "OnUploadMalwareScanning") && contains([for e in azurerm_security_center_subscription_pricing.this["StorageAccounts"].extension : e.name], "SensitiveDataDiscovery")
    error_message = "Defender for Storage must use the V2 subplan with on-upload malware scanning explicitly extended on - Standard tier alone does not guarantee scanning."
  }
  assert {
    condition     = azurerm_security_center_storage_defender.landing.override_subscription_settings_enabled == true && azurerm_security_center_storage_defender.landing.malware_scanning_on_upload_enabled == true && azurerm_security_center_storage_defender.landing.sensitive_data_discovery_enabled == true
    error_message = "The landing account must override subscription settings to publish scan results to the Event Grid topic that gates the router."
  }
}

run "resources_are_tagged_and_in_the_right_region" {
  command = plan

  assert {
    condition     = azurerm_resource_group.main.tags["workload"] == "meridian"
    error_message = "Tag workload=meridian."
  }
  assert {
    condition     = azurerm_resource_group.main.location == var.location
    error_message = "Resource group must use var.location."
  }
}
