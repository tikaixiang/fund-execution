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

# Ingestion & messaging: SFTP landing, events, queues, static egress.

run "landing_account_is_sftp_ready_and_locked_down" {
  command = plan

  assert {
    condition     = azurerm_storage_account.landing.is_hns_enabled == true
    error_message = "SFTP on Blob requires hierarchical namespace."
  }
  assert {
    condition     = azurerm_storage_account.landing.sftp_enabled == true
    error_message = "Landing account must expose the SFTP endpoint."
  }
  assert {
    condition     = contains(["ZRS", "GZRS"], azurerm_storage_account.landing.account_replication_type)
    error_message = "Landing account must be zone redundant (ZRS/GZRS)."
  }
  assert {
    condition     = azurerm_storage_account.landing.min_tls_version == "TLS1_2" && azurerm_storage_account.landing.https_traffic_only_enabled == true
    error_message = "TLS 1.2+ and HTTPS-only are required."
  }
  assert {
    condition     = azurerm_storage_account.landing.allow_nested_items_to_be_public == false
    error_message = "Anonymous blob access must be disabled."
  }
  assert {
    condition     = azurerm_storage_account.landing.network_rules[0].default_action == "Deny"
    error_message = "Landing account firewall must default to Deny."
  }
  assert {
    condition = toset(azurerm_storage_account.landing.network_rules[0].ip_rules) == toset(concat(
      flatten([for p in var.partners : p.allowed_ips if p.delivery == "push"]),
      [for cidr in var.ops_allowed_cidrs : endswith(cidr, "/32") ? trimsuffix(cidr, "/32") : cidr],
    ))
    error_message = "Firewall must allow exactly the push partners' IPs plus the ops egress allow-list (var.ops_allowed_cidrs), nothing else."
  }
}

run "one_landing_container_per_partner" {
  command = plan

  assert {
    condition     = toset(keys(azurerm_storage_container.landing)) == toset(keys(var.partners))
    error_message = "Every partner (push and pull) needs its own landing container."
  }
  assert {
    condition     = alltrue([for k, c in azurerm_storage_container.landing : c.name == "landing-${k}"])
    error_message = "Landing containers must be named landing-<partner>."
  }
}

run "one_sftp_local_user_per_push_partner" {
  command = plan

  assert {
    condition     = length(azurerm_storage_account_local_user.partner) == length([for p in var.partners : p if p.delivery == "push"])
    error_message = "Expect exactly one local user per push partner (8 in the fixture)."
  }
  assert {
    condition     = alltrue([for k in keys(azurerm_storage_account_local_user.partner) : var.partners[k].delivery == "push"])
    error_message = "Pull partners must not get SFTP users."
  }
  assert {
    condition     = alltrue([for u in values(azurerm_storage_account_local_user.partner) : u.ssh_key_enabled == true && u.ssh_password_enabled == false])
    error_message = "Partner SFTP users must use SSH keys only, never passwords."
  }
  assert {
    condition     = alltrue([for k, u in azurerm_storage_account_local_user.partner : u.home_directory == "landing-${k}"])
    error_message = "Each partner's home directory must be its own container, landing-<partner>."
  }
  assert {
    condition = alltrue([
      for u in values(azurerm_storage_account_local_user.partner) :
      length(u.permission_scope) == 1 &&
      u.permission_scope[0].service == "blob" &&
      u.permission_scope[0].permissions[0].delete == false
    ])
    error_message = "Each partner gets exactly one blob scope, without delete."
  }
  assert {
    condition     = alltrue([for k, u in azurerm_storage_account_local_user.partner : u.permission_scope[0].resource_name == "landing-${k}"])
    error_message = "ISOLATION: a partner's scope must be its OWN container only. A home directory does not restrict navigation, so a shared container would expose other partners' files."
  }
  assert {
    condition     = alltrue([for u in values(azurerm_storage_account_local_user.partner) : startswith(u.permission_scope[0].resource_name, "landing-")])
    error_message = "No partner may hold a scope on raw/, extracted/ or archive/."
  }
  assert {
    condition     = alltrue([for u in values(azurerm_storage_account_local_user.partner) : try(u.allow_acl_authorization, false) == false])
    error_message = "Do not mix ACL authorization with container scopes; isolation comes from the container."
  }
}

run "blob_created_events_flow_to_service_bus" {
  command = plan

  assert {
    condition     = azurerm_eventgrid_system_topic.landing.topic_type == "Microsoft.Storage.StorageAccounts"
    error_message = "Event Grid system topic must be on the landing storage account."
  }
  assert {
    condition     = toset(azurerm_eventgrid_system_topic_event_subscription.blob_created.included_event_types) == toset(["Microsoft.Storage.BlobCreated"])
    error_message = "Subscribe to BlobCreated only."
  }
  assert {
    condition     = azurerm_eventgrid_system_topic_event_subscription.blob_created.subject_filter[0].subject_begins_with == "/blobServices/default/containers/landing-"
    error_message = "Only events from landing-<partner> containers should enter the pipeline."
  }
}

run "service_bus_is_premium_private_and_has_all_queues" {
  command = plan

  assert {
    condition     = azurerm_servicebus_namespace.main.sku == "Premium"
    error_message = "Service Bus must be Premium."
  }
  assert {
    condition     = azurerm_servicebus_namespace.main.public_network_access_enabled == false
    error_message = "Service Bus must not be reachable from the internet."
  }
  assert {
    condition     = azurerm_servicebus_namespace.main.local_auth_enabled == false
    error_message = "Disable SAS keys; use Entra ID / Workload Identity."
  }
  assert {
    condition     = azurerm_servicebus_namespace.main.minimum_tls_version == "1.2"
    error_message = "Minimum TLS must be 1.2."
  }
  assert {
    condition     = toset(keys(azurerm_servicebus_queue.this)) == toset(["file-received", "scan-results", "unzip", "parse", "pdf-extract", "reprocess"])
    error_message = "Queues must be exactly: file-received, scan-results, unzip, parse, pdf-extract, reprocess."
  }
  assert {
    condition     = alltrue([for q in values(azurerm_servicebus_queue.this) : q.dead_lettering_on_message_expiration == true && q.max_delivery_count >= 3])
    error_message = "Every queue needs dead-lettering and bounded retries (>=3 deliveries)."
  }
  assert {
    condition     = azurerm_servicebus_queue.this["file-received"].requires_duplicate_detection == true
    error_message = "file-received must de-duplicate repeated BlobCreated events."
  }
}

run "failure_handler_has_its_own_identity_with_receive_on_every_queue" {
  command = plan

  assert {
    condition     = length([azurerm_user_assigned_identity.workload["failure-handler"]]) == 1
    error_message = "The failure handler needs its own workload identity, not the extractor identity."
  }
  assert {
    condition     = alltrue([for q in ["file-received", "scan-results", "unzip", "parse", "pdf-extract", "reprocess"] : azurerm_role_assignment.servicebus["failure-handler-${q}-receive"].role_definition_name == "Azure Service Bus Data Receiver"])
    error_message = "The failure handler must hold Service Bus Data Receiver on all six queues so it can peek every DLQ (including file-received, scan-results and reprocess)."
  }
  assert {
    condition     = !contains(keys(azurerm_role_assignment.servicebus), "extractor-file-received-receive") && !contains(keys(azurerm_role_assignment.servicebus), "extractor-reprocess-receive")
    error_message = "The extraction workers (extractor identity) must not gain receive rights on file-received or reprocess."
  }
}

run "malware_scan_results_gate_the_router_release" {
  command = plan

  assert {
    condition     = azurerm_eventgrid_topic.scan_results.public_network_access_enabled == true
    error_message = "The scan-results topic must allow public network access: Defender for Storage cannot publish to a private-endpoint-only custom topic."
  }
  assert {
    condition     = contains(azurerm_eventgrid_event_subscription.scan_results.included_event_types, "Microsoft.Security.MalwareScanningResult")
    error_message = "The scan-results subscription must forward Microsoft.Security.MalwareScanningResult events to the scan-results queue."
  }
  assert {
    condition     = azurerm_role_assignment.servicebus["router-scan-results-receive"].role_definition_name == "Azure Service Bus Data Receiver"
    error_message = "The router must consume scan-results - a clean verdict is the release trigger for copying into raw/."
  }
  assert {
    condition     = azurerm_role_assignment.router_quarantine_writer.role_definition_name == "Storage Blob Data Contributor"
    error_message = "Malicious files must be movable to quarantine/ (never raw/): the router needs Contributor on the quarantine container only."
  }
}

run "nat_gateway_gives_static_egress_for_pull_jobs" {
  command = plan

  assert {
    condition     = azurerm_public_ip.nat.allocation_method == "Static" && azurerm_public_ip.nat.sku == "Standard"
    error_message = "NAT public IP must be Standard SKU and static so partners can allow-list it."
  }
  assert {
    condition     = azurerm_nat_gateway.egress.sku_name == "Standard"
    error_message = "NAT gateway must be Standard SKU."
  }
  assert {
    condition     = length([azurerm_nat_gateway_public_ip_association.egress, azurerm_subnet_nat_gateway_association.aks]) == 2
    error_message = "NAT gateway must be linked to its public IP and the AKS subnet."
  }
}
