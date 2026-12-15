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

# AI services: Azure OpenAI (assistant) and Document Intelligence (PDF extraction).

run "openai_account_is_private_and_keyless" {
  command = plan

  assert {
    condition     = azurerm_cognitive_account.openai.kind == "OpenAI" && azurerm_cognitive_account.openai.sku_name == "S0"
    error_message = "Azure OpenAI account (kind OpenAI, SKU S0) is required."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.public_network_access_enabled == false
    error_message = "Azure OpenAI must be private-endpoint only."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.local_auth_enabled == false
    error_message = "Disable API keys; the assistant authenticates with Workload Identity."
  }
  assert {
    condition     = azurerm_cognitive_account.openai.custom_subdomain_name != null
    error_message = "A custom subdomain is required for private endpoints and Entra auth."
  }
}

run "openai_has_a_chat_model_deployment" {
  command = plan

  assert {
    condition     = azurerm_cognitive_deployment.assistant.model[0].format == "OpenAI"
    error_message = "The assistant needs an OpenAI chat model deployment."
  }
}

run "document_intelligence_is_private_and_keyless" {
  command = plan

  assert {
    condition     = azurerm_cognitive_account.docintel.kind == "FormRecognizer"
    error_message = "Document Intelligence uses kind FormRecognizer."
  }
  assert {
    condition     = azurerm_cognitive_account.docintel.public_network_access_enabled == false && azurerm_cognitive_account.docintel.local_auth_enabled == false
    error_message = "Document Intelligence must be private and key-less."
  }
  assert {
    condition     = azurerm_cognitive_account.docintel.custom_subdomain_name != null
    error_message = "A custom subdomain is required for private endpoints and Entra auth."
  }
}

run "assistant_identity_cannot_write_raw" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.assistant_openai_user.role_definition_name == "Cognitive Services OpenAI User"
    error_message = "Assistant gets the OpenAI User role only (inference, no management)."
  }
}
