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

# Ops team access: WAF IP allow-list at the ingress + Entra Conditional Access.

run "ingress_is_application_gateway_for_containers" {
  command = plan

  assert {
    condition     = length([azurerm_application_load_balancer.ops, azurerm_application_load_balancer_frontend.ops]) == 2
    error_message = "Application Gateway for Containers and its frontend must exist."
  }
  assert {
    condition     = length([azurerm_user_assigned_identity.alb_controller, azurerm_role_assignment.alb_controller_config_manager, azurerm_role_assignment.alb_controller_network, azurerm_role_assignment.alb_controller_node_reader, azurerm_federated_identity_credential.alb_controller]) == 5
    error_message = "The ALB controller identity, its three role assignments and its federated credential must exist, or Gateway API objects will never program the AGC."
  }
  assert {
    condition     = azurerm_role_assignment.alb_controller_config_manager.role_definition_name == "AppGw for Containers Configuration Manager" && azurerm_federated_identity_credential.alb_controller.name == "azure-alb-identity" && azurerm_federated_identity_credential.alb_controller.subject == "system:serviceaccount:azure-alb-system:alb-controller-sa"
    error_message = "ALB controller must hold Configuration Manager on the AGC resource group and federate to the Helm chart's service account subject under the prescribed azure-alb-identity credential name."
  }
}

run "waf_blocks_everything_except_ops_ips" {
  command = plan

  assert {
    condition     = azurerm_web_application_firewall_policy.ops.policy_settings[0].enabled == true && azurerm_web_application_firewall_policy.ops.policy_settings[0].mode == "Prevention"
    error_message = "WAF must be enabled in Prevention mode."
  }
  assert {
    condition = length([
      for r in azurerm_web_application_firewall_policy.ops.custom_rules : r
      if r.action == "Block" &&
      r.rule_type == "MatchRule" &&
      r.match_conditions[0].match_variables[0].variable_name == "RemoteAddr" &&
      r.match_conditions[0].operator == "IPMatch" &&
      r.match_conditions[0].negation_condition == true &&
      toset(r.match_conditions[0].match_values) == toset(var.ops_allowed_cidrs)
    ]) == 1
    error_message = "Need exactly one custom rule: Block when RemoteAddr is NOT in var.ops_allowed_cidrs."
  }
  assert {
    condition     = azurerm_web_application_firewall_policy.ops.managed_rules[0].managed_rule_set[0].type == "Microsoft_DefaultRuleSet"
    error_message = "Managed OWASP-style rules (Default Rule Set) must be enabled."
  }
}

run "entra_trusted_location_matches_waf_allowlist" {
  command = plan

  assert {
    condition     = azuread_named_location.ops.ip[0].trusted == true
    error_message = "Ops IPs must be a trusted named location."
  }
  assert {
    condition     = toset(azuread_named_location.ops.ip[0].ip_ranges) == toset(var.ops_allowed_cidrs)
    error_message = "Entra named location and WAF allow-list must use the same CIDRs."
  }
}

run "ops_hostname_gets_dns_zone_and_cname_to_frontend" {
  command = plan

  variables {
    ops_hostname                    = "ops.example.com"
    ops_tls_certificate_secret_name = "ops-tls-cert"
    ops_tls_key_secret_name         = "ops-tls-key"
  }

  assert {
    condition     = length(azurerm_dns_zone.ops) == 1 && azurerm_dns_zone.ops[0].name == "example.com"
    error_message = "Setting ops_hostname must create the parent Azure DNS zone."
  }
  assert {
    condition     = length(azurerm_dns_cname_record.ops) == 1 && azurerm_dns_cname_record.ops[0].name == "ops" && azurerm_dns_cname_record.ops[0].zone_name == "example.com"
    error_message = "The ops hostname must be a CNAME record in the managed zone, pointing at the AGC frontend (TLS terminates there)."
  }
}

run "conditional_access_is_enforced" {
  command = plan

  assert {
    condition     = azuread_conditional_access_policy.ops_ip_restriction.state == "enabled"
    error_message = "Conditional Access must be enforced, not report-only."
  }
  assert {
    condition     = contains(azuread_conditional_access_policy.ops_ip_restriction.conditions[0].locations[0].included_locations, "All") && length(azuread_conditional_access_policy.ops_ip_restriction.conditions[0].locations[0].excluded_locations) == 1
    error_message = "Policy must target all locations and exclude only the trusted ops location."
  }
  assert {
    condition     = contains(azuread_conditional_access_policy.ops_ip_restriction.grant_controls[0].built_in_controls, "block")
    error_message = "Sign-ins from outside trusted IPs must be blocked."
  }
}
