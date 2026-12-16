# Event Grid -> Service Bus: the ingestion pipeline's front door.
#
# A BlobCreated on any landing-* container lands exactly once on
# `file-received` - that is intake only (the router records RECEIVED and
# stops). The file moves when its malware scan result lands on
# `scan-results`: clean verdicts release the copy into `raw/`, malicious
# verdicts route the blob to `quarantine/` (see the scan-results topic at
# the bottom of this file and security.tf). Everything downstream
# (unzip -> parse / pdf-extract) is Service Bus-to-Service-Bus, scaled by
# KEDA on queue depth. Event Grid's own managed identity delivers, so no
# SAS key exists for it to leak.
resource "azurerm_eventgrid_system_topic" "landing" {
  name                = "egst-${var.workload}-landing"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  source_resource_id = azurerm_storage_account.landing.id
  topic_type             = "Microsoft.Storage.StorageAccounts"

  identity {
    type = "SystemAssigned"
  }

  tags = merge(local.tags, { role = "messaging" })
}

# Event Grid authenticates to Service Bus as the system topic's identity. The
# grant lives here, next to the subscription that needs it, because the
# subscription create fails without it.
# Dead-letter write grant for the same topic identity, on the deadletter
# container only (storage_data.tf). Without it the subscription create
# fails; with it, exhausted events are preserved as blobs for inspection
# and manual replay instead of being dropped after the retry TTL.
resource "azurerm_role_assignment" "eventgrid_deadletter_writer" {
  scope                = azurerm_storage_container.deadletter.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_eventgrid_system_topic.landing.identity[0].principal_id
}

resource "azurerm_role_assignment" "eventgrid_servicebus_sender" {
  scope                = azurerm_servicebus_namespace.main.id
  role_definition_name = "Azure Service Bus Data Sender"
  principal_id         = azurerm_eventgrid_system_topic.landing.identity[0].principal_id
}

resource "azurerm_eventgrid_system_topic_event_subscription" "blob_created" {
  name                = "blob-created-to-file-received"
  resource_group_name = azurerm_resource_group.main.name
  system_topic        = azurerm_eventgrid_system_topic.landing.name

  included_event_types = ["Microsoft.Storage.BlobCreated"]

  subject_filter {
    subject_begins_with = "/blobServices/default/containers/landing-"
  }

  service_bus_queue_id = azurerm_servicebus_queue.this["file-received"].id

  delivery_identity {
    type = "SystemAssigned"
  }

  # Events that exhaust the retry policy (30 attempts / 1440 minutes) are
  # written to the deadletter container rather than dropped - the ingestion
  # edge's equivalent of the per-queue Service Bus DLQs below.
  storage_blob_dead_letter_destination {
    storage_account_id          = azurerm_storage_account.data.id
    storage_blob_container_name = azurerm_storage_container.deadletter.name
  }

  dead_letter_identity {
    type = "SystemAssigned"
  }

  depends_on = [
    azurerm_role_assignment.eventgrid_servicebus_sender,
    azurerm_role_assignment.eventgrid_deadletter_writer,
  ]

  retry_policy {
    event_time_to_live            = 1440
    max_delivery_attempts         = 30
  }
}

# ---------------------------------------------------------------------------
# Service Bus
# ---------------------------------------------------------------------------
# Premium because: private link, Entra-only (local_auth_enabled = false needs
# Premium or Standard... Premium is what gives the private endpoint), and
# zone-redundant messaging partitions. SAS keys are off everywhere - every
# sender/receiver above authenticates with a workload identity.

resource "azurerm_servicebus_namespace" "main" {
  name                = "sbns-${var.workload}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  sku      = "Premium"
  capacity = 1

  local_auth_enabled            = false
  public_network_access_enabled = false
  minimum_tls_version           = "1.2"

  tags = merge(local.tags, { role = "messaging" })
}

locals {
  servicebus_queues = {
    "file-received" = {
      requires_duplicate_detection = true
    }
    "scan-results"  = { requires_duplicate_detection = false }
    "unzip"         = { requires_duplicate_detection = false }
    "parse"         = { requires_duplicate_detection = false }
    "pdf-extract"   = { requires_duplicate_detection = false }
    "reprocess"     = { requires_duplicate_detection = false }
  }
}

resource "azurerm_servicebus_queue" "this" {
  for_each = local.servicebus_queues

  name                         = each.key
  namespace_id                 = azurerm_servicebus_namespace.main.id
  requires_duplicate_detection = each.value.requires_duplicate_detection

  # BlobCreated is at-least-once, so the hours-long window on file-received is
  # what turns a redelivered event into a no-op instead of a second copy
  # attempt. Every queue dead-letters on expiry and after bounded deliveries:
  # a poison file must stop at a queue an operator can see, not retry forever.
  duplicate_detection_history_time_window = each.value.requires_duplicate_detection ? "PT6H" : null
  dead_lettering_on_message_expiration    = true
  max_delivery_count                      = 10
  lock_duration                           = "PT5M"
  max_size_in_megabytes                   = 1024
}

# Queue-scoped sender/receiver grants for the workload identities
# (local.servicebus_grants). Namespace scope would let the router receive
# from pdf-extract and the API drain reprocess; queue scope does not.
resource "azurerm_role_assignment" "servicebus" {
  for_each = local.servicebus_grants

  scope                = azurerm_servicebus_queue.this[each.value.queue].id
  role_definition_name = each.value.role
  principal_id         = azurerm_user_assigned_identity.workload[each.value.identity].principal_id
}

# ---------------------------------------------------------------------------
# Malware scan results: Defender (security.tf) -> custom topic -> queue
# ---------------------------------------------------------------------------
# Defender publishes every landing blob's verdict here; the subscription
# below forwards it to `scan-results`, which is the router's release
# trigger. Two deliberate exceptions to this stack's private-by-default
# posture, both forced by Defender:
#
#   * The topic must allow public network access - Defender for Storage
#     cannot publish to a private-endpoint-only custom topic. Ingestion
#     is still authenticated (the Defender service principal needs
#     EventGrid Data Sender on the topic; verify that assignment exists
#     after first apply - the portal grants it when the topic is picked
#     in Defender settings, and the settings PUT in security.tf is what
#     points Defender at this topic), and nothing reads from the topic
#     except the subscription below.
#   * The topic is in the same region as the landing account, which
#     Defender requires for scan-result delivery.
resource "azurerm_eventgrid_topic" "scan_results" {
  name                = "egct-${var.workload}-scanresults"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  public_network_access_enabled = true

  identity {
    type = "SystemAssigned"
  }

  tags = merge(local.tags, { role = "messaging" })
}

# The topic's own identity delivers to Service Bus and dead-letters to the
# same container the storage system topic uses - each topic has its own
# system-assigned principal, so both grants are per-topic here.
resource "azurerm_role_assignment" "scan_result_topic_servicebus_sender" {
  scope                = azurerm_servicebus_namespace.main.id
  role_definition_name = "Azure Service Bus Data Sender"
  principal_id         = azurerm_eventgrid_topic.scan_results.identity[0].principal_id
}

resource "azurerm_role_assignment" "scan_result_topic_deadletter_writer" {
  scope                = azurerm_storage_container.deadletter.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_eventgrid_topic.scan_results.identity[0].principal_id
}

resource "azurerm_eventgrid_event_subscription" "scan_results" {
  name  = "malware-scan-results"
  scope = azurerm_eventgrid_topic.scan_results.id

  included_event_types = ["Microsoft.Security.MalwareScanningResult"]
  service_bus_queue_id = azurerm_servicebus_queue.this["scan-results"].id

  delivery_identity {
    type = "SystemAssigned"
  }

  dead_letter_identity {
    type = "SystemAssigned"
  }

  storage_blob_dead_letter_destination {
    storage_account_id          = azurerm_storage_account.data.id
    storage_blob_container_name = azurerm_storage_container.deadletter.name
  }

  retry_policy {
    event_time_to_live    = 1440
    max_delivery_attempts = 30
  }

  depends_on = [
    azurerm_role_assignment.scan_result_topic_servicebus_sender,
    azurerm_role_assignment.scan_result_topic_deadletter_writer,
  ]
}
