# AI services, both private-endpoint-only and key-less (Entra / Workload
# Identity):
#
#   openai   - the ops assistant (azurerm_cognitive_deployment.assistant).
#              The assistant identity holds Cognitive Services OpenAI User and
#              nothing else: inference, no management, no data-plane access.
#   docintel - Document Intelligence (FormRecognizer kind) for PDF key-figure
#              extraction, called by the extractor identity.
#
# custom_subdomain_name is mandatory on both: private-link hostnames and
# Entra-token calls to the `*.openai.azure.com` / `*.cognitiveservices.azure.com`
# endpoints require it, and it is immutable once set.
resource "azurerm_cognitive_account" "openai" {
  name                = "oai-${var.workload}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  kind     = "OpenAI"
  sku_name = "S0"

  custom_subdomain_name             = "oai-${var.workload}${random_string.suffix.result}"
  public_network_access_enabled     = false
  local_auth_enabled                = false
  outbound_network_access_restricted = false

  network_acls {
    default_action = "Deny"
    bypass         = "AzureServices"
  }

  tags = merge(local.tags, { role = "ai" })
}

resource "azurerm_cognitive_deployment" "assistant" {
  name                 = "assistant"
  cognitive_account_id = azurerm_cognitive_account.openai.id

  model {
    format  = "OpenAI"
    name    = var.openai_model_name
    version = var.openai_model_version
  }

  sku {
    name     = "GlobalStandard"
    capacity = var.openai_model_capacity
  }
}

resource "azurerm_cognitive_account" "docintel" {
  name                = "di-${var.workload}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  kind     = "FormRecognizer"
  sku_name = "S0"

  custom_subdomain_name         = "di-${var.workload}${random_string.suffix.result}"
  public_network_access_enabled = false
  local_auth_enabled            = false

  network_acls {
    default_action = "Deny"
    bypass         = "AzureServices"
  }

  tags = merge(local.tags, { role = "ai" })
}
