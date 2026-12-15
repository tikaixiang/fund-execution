# Only values that cross a boundary leave this stack. Everything else is
# either wired internally or derivable from the configuration, so it stays in
# state.

# Handed to pull partners so they can allow-list our collector on their SFTP
# servers / APIs. Assigned by Azure, so it cannot be derived from the config.
output "egress_ip_address" {
  description = "Static NAT gateway egress IP that pull partners must allow-list."
  value       = azurerm_public_ip.nat.ip_address
}

# Pull-partner destination CIDRs, split by protocol for the collector's
# egress NetworkPolicy (infra/k8s/40-networkpolicies.yaml, rendered by CI
# between the BEGIN/END markers in allow-collector-internet). Bare IPs are
# normalised to /32s, which is the form ipBlock.cidr requires.
output "collector_sftp_destination_cidrs" {
  description = "Pinned destination CIDRs for SFTP pull partners (collector egress, TCP 22)."
  value = distinct(sort(flatten([
    for partner in var.partners : [
      for c in try(partner.pull.destination_cidrs, []) :
      strcontains(c, "/") ? c : "${c}/32"
    ] if try(partner.pull.protocol, null) == "sftp"
  ])))
}

output "collector_api_destination_cidrs" {
  description = "Declared destination CIDRs for API pull partners (collector egress, TCP 443; not exclusively enforced - 443 is open for Entra token exchange)."
  value = distinct(sort(flatten([
    for partner in var.partners : [
      for c in try(partner.pull.destination_cidrs, []) :
      strcontains(c, "/") ? c : "${c}/32"
    ] if try(partner.pull.protocol, null) == "api"
  ])))
}

# Onboarding a partner means sending them a username and a host, and the
# storage account name carries a random suffix, so it cannot be reconstructed
# from config.
output "partner_sftp" {
  description = "Per-partner SFTP connection details, ready to hand to the partner."
  value = {
    for slug in keys(azurerm_storage_account_local_user.partner) : slug => {
      username  = "${azurerm_storage_account.landing.name}.${slug}"
      container = azurerm_storage_container.landing[slug].name
      command   = "sftp ${azurerm_storage_account.landing.name}.${slug}@${azurerm_storage_account.landing.name}.blob.core.windows.net"
    }
  }
}

# The ops UI hostname. Assigned by the AGC frontend, so it cannot be derived
# from config; ops bookmark this.
output "ops_ui_fqdn" {
  description = "Fully qualified domain name of the ops UI frontend."
  value       = azurerm_application_load_balancer_frontend.ops.fully_qualified_domain_name
}

# Custom hostname for the Gateway routes when var.ops_hostname is set; null
# otherwise (routes then use ops_ui_fqdn).
output "ops_hostname" {
  description = "Custom ops UI hostname for the TLS listener, if configured."
  value       = var.ops_hostname
}

# Values consumed by the Kubernetes manifests in infra/k8s. Each crosses the
# Terraform → cluster boundary and cannot be derived from config alone (random
# suffixes, Azure-assigned endpoints, generated identities).
output "workload_identity_client_ids" {
  description = "Client ID per workload identity, for the azure.workload.identity/client-id annotation on its Kubernetes service account."
  value = {
    for key, identity in azurerm_user_assigned_identity.workload : key => identity.client_id
  }
}

# PostgreSQL Flexible Server Entra logins use the managed identity's name
# as the principal/role name (id-<workload>-<key>, e.g. id-meridian-router),
# not the short identity key - rendered into POSTGRES_USER by CI.
output "workload_identity_names" {
  description = "Managed identity name per workload identity, for POSTGRES_USER (PostgreSQL Entra role names must match the identity name)."
  value = {
    for key, identity in azurerm_user_assigned_identity.workload : key => identity.name
  }
}

output "postgres_fqdn" {
  description = "Fully qualified domain name of the PostgreSQL Flexible Server."
  value       = azurerm_postgresql_flexible_server.main.fqdn
}

output "servicebus_host" {
  description = "Service Bus namespace host (sbns-<workload>.servicebus.windows.net)."
  value       = "${azurerm_servicebus_namespace.main.name}.servicebus.windows.net"
}

output "key_vault_name" {
  description = "Key Vault name, for the CSI SecretProviderClass objects."
  value       = azurerm_key_vault.main.name
}

output "openai_endpoint" {
  description = "Azure OpenAI endpoint for the assistant."
  value       = azurerm_cognitive_account.openai.endpoint
}

output "document_intelligence_endpoint" {
  description = "Document Intelligence endpoint for the PDF extractor."
  value       = azurerm_cognitive_account.docintel.endpoint
}

# Consumed by the ALB controller Helm install (pipeline DeployK8s step and
# infra/k8s/README.md): client_id is the albController.podIdentity.clientID
# Helm value; resource_id is exported for operator reference.
output "alb_controller_identity" {
  description = "Managed identity backing the AGC ALB controller (client_id + resource_id for Helm values)."
  value = {
    client_id   = azurerm_user_assigned_identity.alb_controller.client_id
    resource_id = azurerm_user_assigned_identity.alb_controller.id
  }
}

# Names echoed for manifest rendering (CI render step substitutes them into
# 03-secretproviderclasses.yaml); values are the tfvars inputs of the same names.
output "ops_tls_certificate_secret_name" {
  description = "Key Vault TLS certificate secret name for the AGC HTTPS listener, if configured."
  value       = var.ops_tls_certificate_secret_name
}

output "ops_tls_key_secret_name" {
  description = "Key Vault TLS key secret name for the AGC HTTPS listener, if configured."
  value       = var.ops_tls_key_secret_name
}

# BYO binding for the Gateway object: alb-id annotation value (infra/k8s/30-gateway.yaml).
output "alb_resource_id" {
  description = "Resource ID of alb-<workload>-ops, for the Gateway alb-id annotation in the BYO deployment model."
  value       = azurerm_application_load_balancer.ops.id
}

output "acr_login_server" {
  description = "ACR login server for image references in manifests."
  value       = azurerm_container_registry.main.login_server
}

# The names a partner/operator needs that include the random suffix:
# storage accounts are globally unique and the suffix is persisted in state.
output "storage_accounts" {
  description = "Storage account names (landing drop zone and the internal data account)."
  value = {
    landing = azurerm_storage_account.landing.name
    data    = azurerm_storage_account.data.name
  }
}
