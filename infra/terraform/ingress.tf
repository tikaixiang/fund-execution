# Ops ingress: Application Gateway for Containers (AGC) in front of the ops
# UI, with the WAF policy attached as its security policy.
#
# Two gates, deliberately independent (same pattern as the storage firewall path):
#
#   * WAF custom rule - blocks every RemoteAddr not in var.ops_allowed_cidrs
#     before the request reaches a pod. This is the network gate.
#   * Entra Conditional Access (ops_access.tf) - blocks sign-in from outside
#     the same ranges. This is the identity gate.
#
# Either one alone is bypassable in a way the other is not; together a
# misconfiguration in one still leaves the other.
#
# The ALB itself needs its delegated subnet association before the frontend
# resolves. TLS terminates at the frontend: when var.ops_hostname is set,
# the DNS zone + CNAME below point the custom name at this frontend and the
# Gateway's HTTPS listener (infra/k8s/30-gateway.yaml) presents the ops-tls
# Secret synced from Key Vault by the CSI driver. The certificate itself is
# issued outside this stack and uploaded as PEM cert/key secrets named by
# var.ops_tls_*_secret_name.
resource "azurerm_application_load_balancer" "ops" {
  name                = "alb-${var.workload}-ops"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = "ingress" })
}

resource "azurerm_application_load_balancer_subnet_association" "ops" {
  name                      = "agc-${var.workload}-ops"
  application_load_balancer_id = azurerm_application_load_balancer.ops.id
  subnet_id                 = azurerm_subnet.agc.id
}

resource "azurerm_application_load_balancer_frontend" "ops" {
  name                        = "ops"
  application_load_balancer_id = azurerm_application_load_balancer.ops.id

  depends_on = [azurerm_application_load_balancer_subnet_association.ops]
}

# WAF policy for AGC via the ALB security policy resource. Prevention mode,
# Microsoft_DefaultRuleSet managed rules, plus exactly one custom rule: block
# any client whose RemoteAddr is not an ops egress range.
resource "azurerm_web_application_firewall_policy" "ops" {
  name                = "waf-${var.workload}-ops"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  policy_settings {
    enabled                     = true
    mode                        = "Prevention"
    request_body_check          = true
    file_upload_limit_in_mb     = 100
    max_request_body_size_in_kb = 128
  }

  managed_rules {
    managed_rule_set {
      type    = "Microsoft_DefaultRuleSet"
      version = "2.1"
    }
  }

  custom_rules {
    name     = "allow-ops-only"
    priority = 100
    rule_type = "MatchRule"
    action    = "Block"

    match_conditions {
      operator           = "IPMatch"
      negation_condition = true

      match_variables {
        variable_name = "RemoteAddr"
      }

      match_values = var.ops_allowed_cidrs
    }
  }

  tags = merge(local.tags, { role = "ingress" })
}

resource "azurerm_application_load_balancer_security_policy" "ops" {
  name                         = "waf-${var.workload}-ops"
  application_load_balancer_id = azurerm_application_load_balancer.ops.id
  web_application_firewall_policy_id = azurerm_web_application_firewall_policy.ops.id
  location                     = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = "ingress" })
}

# ---------------------------------------------------------------------------
# Custom hostname + TLS termination (optional, driven by var.ops_hostname)
# ---------------------------------------------------------------------------
# TLS terminates at the AGC frontend: the Gateway's HTTPS listener in
# infra/k8s/30-gateway.yaml presents the ops-tls Secret (synced from Key
# Vault by the CSI driver) and the WAF inspects the decrypted request. This
# file owns the DNS side: the parent zone and the name CNAME'd to the
# frontend FQDN. The zone is the hostname minus its first label, so
# ops.example.com manages example.com here - delegate sub-zones at your
# registrar if you use a deeper name. Resources exist only when
# var.ops_hostname is set.
locals {
  ops_dns_zone_name = var.ops_hostname == null ? null : join(".", slice(split(".", var.ops_hostname), 1, length(split(".", var.ops_hostname))))
  ops_record_name   = var.ops_hostname == null ? null : split(".", var.ops_hostname)[0]
}

resource "azurerm_dns_zone" "ops" {
  count = var.ops_hostname == null ? 0 : 1

  name                = local.ops_dns_zone_name
  resource_group_name = azurerm_resource_group.main.name

  tags = merge(local.tags, { role = "ingress" })
}

# ---------------------------------------------------------------------------
# ALB controller identity
# ---------------------------------------------------------------------------
# The AGC data plane is Azure-managed, but something in the cluster must
# program it from Gateway API objects: the ALB controller (Helm-installed,
# see infra/k8s/README.md). It runs as this dedicated identity - kept out of
# local.workload_identities because it is platform plumbing, not an
# application workload, and its subject (azure-alb-system/alb-controller-sa)
# is fixed by the Helm chart.
#
# Permissions follow the BYO deployment model (this stack creates the AGC
# and its association; the controller only programs routes):
#   * Reader on the AKS node resource group (discover cluster resources)
#   * AppGw for Containers Configuration Manager on this resource group
#     (configure the AGC resource and its frontends/security policy)
#   * Network Contributor on snet-agc (join association subnet)
resource "azurerm_user_assigned_identity" "alb_controller" {
  name                = "id-${var.workload}-alb-controller"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = "ingress" })
}

resource "azurerm_role_assignment" "alb_controller_node_reader" {
  scope                = azurerm_kubernetes_cluster.main.node_resource_group_id
  role_definition_name = "Reader"
  principal_id         = azurerm_user_assigned_identity.alb_controller.principal_id
}

resource "azurerm_role_assignment" "alb_controller_config_manager" {
  scope                = azurerm_resource_group.main.id
  role_definition_name = "AppGw for Containers Configuration Manager"
  principal_id         = azurerm_user_assigned_identity.alb_controller.principal_id
}

resource "azurerm_role_assignment" "alb_controller_network" {
  scope                = azurerm_subnet.agc.id
  role_definition_name = "Network Contributor"
  principal_id         = azurerm_user_assigned_identity.alb_controller.principal_id
}

resource "azurerm_federated_identity_credential" "alb_controller" {
  # The name is prescribed by Microsoft's ALB controller samples/docs
  # ("azure-alb-identity"); the subject is the Helm chart's service account.
  name                      = "azure-alb-identity"
  user_assigned_identity_id = azurerm_user_assigned_identity.alb_controller.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.main.oidc_issuer_url
  subject                   = "system:serviceaccount:azure-alb-system:alb-controller-sa"
}

resource "azurerm_dns_cname_record" "ops" {
  count = var.ops_hostname == null ? 0 : 1

  name                = local.ops_record_name
  zone_name           = azurerm_dns_zone.ops[0].name
  resource_group_name = azurerm_resource_group.main.name
  ttl                 = 300
  record              = azurerm_application_load_balancer_frontend.ops.fully_qualified_domain_name

  tags = merge(local.tags, { role = "ingress" })
}
