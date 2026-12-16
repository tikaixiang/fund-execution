# Identities for the workloads that run in AKS.
#
# Five, not one, because the boundary that actually matters is "what can a
# compromised component do":
#
#   router          - records landing arrivals, on a clean scan writes originals
#                     to `raw` and hands off to unzip (malicious scans go to
#                     `quarantine/` instead). Cannot read `extracted` output.
#   extractor       - reads `raw`, writes `extracted`, calls Document Intelligence.
#                     Cannot write `raw`, so a parser bug can only damage the
#                     reproducible copy.
#   failure-handler - peeks every queue's DLQ and writes FAILED status in
#                     PostgreSQL. Service Bus receive on all six queues only:
#                     no send, no storage, no vault secrets.
#   api             - READ ONLY on storage everywhere; the one write it may do is
#                     enqueue a reprocess. A compromised ops web UI can enumerate
#                     and download, but cannot delete, overwrite or purge anything.
#   assistant       - the AI chat backend. Inference against OpenAI only; no storage,
#                     no queue, no database write. It asks questions about file
#                     status through the API, it does not hold the records itself.
#
# `archive` deliberately has no identity: movement into it is a lifecycle
# management rule, not an application operation.
#
# These are user-assigned managed identities federated to one Kubernetes
# service account each (see local.workload_identities). Nothing here uses an
# account key or a SAS-policy key, so Entra-only auth everywhere does not break
# the workloads.
resource "azurerm_user_assigned_identity" "workload" {
  for_each = local.workload_identities

  name                = "id-${var.workload}-${each.key}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location

  tags = merge(local.tags, { role = each.key })
}

# One federated credential per identity, bound to exactly one Kubernetes
# service account and namespace. This is what lets a pod exchange its projected
# service account token for an Entra token without any secret being stored in
# the cluster. The subjects come from local.workload_identities, so a service
# account in `ingest` cannot be repointed at the `ops` identity by renaming it.
resource "azurerm_federated_identity_credential" "workload" {
  for_each = local.workload_identities

  name                      = "fc-${each.key}"
  user_assigned_identity_id = azurerm_user_assigned_identity.workload[each.key].id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = azurerm_kubernetes_cluster.main.oidc_issuer_url
  subject                   = each.value
}

# ---------------------------------------------------------------------------
# Storage grants. Container-scoped wherever the role allows it, so the blast
# radius of a wrong assignment is one container rather than the whole account.
# The landing grants are account-scoped because that account is one transient
# pool: the router has to purge whichever `landing-<slug>` container a file
# arrived in.
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "router_raw_writer" {
  scope                = azurerm_storage_container.raw.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.workload["router"].principal_id
}

# Malicious-verdict path: the router moves flagged landing blobs here
# instead of `raw/`. Container-scoped like the raw grant; no other
# identity is granted on quarantine (the ops API cannot download from
# it, the extractor cannot read it - investigation access is break-glass).
resource "azurerm_role_assignment" "router_quarantine_writer" {
  scope                = azurerm_storage_container.quarantine.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.workload["router"].principal_id
}

resource "azurerm_role_assignment" "router_landing" {
  scope                = azurerm_storage_account.landing.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.workload["router"].principal_id
}

resource "azurerm_role_assignment" "workers_raw_reader" {
  scope                = azurerm_storage_container.raw.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_user_assigned_identity.workload["extractor"].principal_id
}

resource "azurerm_role_assignment" "extractor_extracted_writer" {
  scope                = azurerm_storage_container.extracted.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.workload["extractor"].principal_id
}

# Ops API: read only, everywhere. The browser can never write through it.
resource "azurerm_role_assignment" "api_raw_reader" {
  scope                = azurerm_storage_container.raw.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_user_assigned_identity.workload["api"].principal_id
}

resource "azurerm_role_assignment" "api_extracted_reader" {
  scope                = azurerm_storage_container.extracted.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_user_assigned_identity.workload["api"].principal_id
}

resource "azurerm_role_assignment" "api_landing_reader" {
  scope                = azurerm_storage_account.landing.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_user_assigned_identity.workload["api"].principal_id
}

# The API mints a short-lived user-delegation SAS for the file the operator
# clicked, and the browser then fetches the blob straight from storage.
# This role has to sit at account scope: it grants
# `blobServices/generateUserDelegationKey/action`, an account-level operation,
# so a container-scoped grant would not authorise the call. Both accounts get
# it - a file that FAILED before the copy to `raw` exists only on landing
# (not scanned yet) or in `quarantine/` (malicious; app logic must refuse
# to mint download SASes for malicious files regardless of this grant).
resource "azurerm_role_assignment" "api_blob_delegator" {
  scope                = azurerm_storage_account.data.id
  role_definition_name = "Storage Blob Delegator"
  principal_id         = azurerm_user_assigned_identity.workload["api"].principal_id
}

resource "azurerm_role_assignment" "api_blob_delegator_landing" {
  scope                = azurerm_storage_account.landing.id
  role_definition_name = "Storage Blob Delegator"
  principal_id         = azurerm_user_assigned_identity.workload["api"].principal_id
}

# The pull collector runs as the router identity: on a schedule it reads a
# partner's SFTP server or API over the NAT egress, drops the file into that
# partner's landing container, and lets the usual BlobCreated path take over.
# No separate identity, because the collector touches exactly what the router
# already touches.

# ---------------------------------------------------------------------------
# Key Vault grants. The vault holds the only secrets that cannot be a workload
# identity token: pull-partner credentials (SFTP passwords are the vendors',
# not ours), and it is also where the Key Vault CSI driver mounts config.
# Secrets User reads a secret value; Secrets Officer is deliberately withheld
# from every workload - rotation is a Terraform / operator action, not a pod
# action. The vault's own Entra admin is raised out-of-band; nothing in this
# stack can mint a vault admin role assignment for itself.
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "workload_key_vault_secrets_user" {
  for_each = toset(["router", "extractor", "api"])

  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.workload[each.key].principal_id
}

# The kubelet identity reads secrets on behalf of the CSI driver when a pod
# has no workload identity of its own (system pods). It gets the same narrow
# read; it cannot write or list beyond what the driver asks for.
resource "azurerm_role_assignment" "kubelet_key_vault_secrets_user" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.kubelet.principal_id
}

# ---------------------------------------------------------------------------
# AI grants
# ---------------------------------------------------------------------------

resource "azurerm_role_assignment" "assistant_openai_user" {
  scope                = azurerm_cognitive_account.openai.id
  role_definition_name = "Cognitive Services OpenAI User"
  principal_id         = azurerm_user_assigned_identity.workload["assistant"].principal_id
}

resource "azurerm_role_assignment" "extractor_docintel_user" {
  scope                = azurerm_cognitive_account.docintel.id
  role_definition_name = "Cognitive Services User"
  principal_id         = azurerm_user_assigned_identity.workload["extractor"].principal_id
}
