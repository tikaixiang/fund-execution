locals {
  # Two accounts, two very different lifecycles:
  #
  #   landing - partner-facing SFTP drop zone. Needs HNS (an SFTP prerequisite),
  #             holds files for minutes, and is purged after the copy.
  #   data    - internal system of record. Flat namespace, so blob versioning,
  #             change feed and container-level WORM are all available.
  #
  # The tag and the naming token are the same value: "meridian" is short enough
  # to embed in globally unique storage account names - 2 + 8 + 3 + 6 = 19
  # characters against the 24-character limit.
  landing_account_name = "st${var.workload}lnd${random_string.suffix.result}"
  data_account_name    = "st${var.workload}dat${random_string.suffix.result}"

  # One landing container per partner. This is the isolation boundary: an SFTP
  # local user's permission scope is per container, and SFTP cannot traverse
  # between containers on a single connection. Pull partners get one too,
  # because the collector writes into the same drop zone.
  landing_containers = {
    for slug in keys(var.partners) : slug => "landing-${slug}"
  }

  # Only push partners get SFTP credentials. `partners` validation guarantees
  # they each carry a key, so this is exactly the set that can be onboarded.
  push_partners = {
    for slug, partner in var.partners : slug => partner
    if partner.delivery == "push"
  }

  # The storage firewall is account-level only - Azure has no per-local-user
  # network control. Partner egress IPs are therefore aggregated onto the
  # landing account, and isolation between partners is enforced by container
  # permission scope instead. The data account never sees partner IPs at all.
  #
  # Operators are additionally admitted from var.ops_allowed_cidrs (the
  # corporate VPN egress): with no point-to-site VPN, that explicit IP
  # allow-list is their network condition for reaching storage, mirroring the
  # WAF allow-list in front of the UI. The same list guards the data account.
  #
  # Storage firewall ip_rules reject prefixes longer than /30, so /32 entries
  # are written as bare IPs here. The WAF and the Entra named location keep the
  # CIDR form - they accept (and for Entra require) /32. A /31 does not survive
  # this transform either: list the two /32 hosts, or widen to the enclosing /30.
  ops_storage_ip_rules = [
    for cidr in var.ops_allowed_cidrs :
    endswith(cidr, "/32") ? trimsuffix(cidr, "/32") : cidr
  ]

  landing_ip_rules = distinct(concat(
    flatten([
      for partner in values(var.partners) : partner.allowed_ips
      if partner.delivery == "push"
    ]),
    local.ops_storage_ip_rules,
  ))

  tags = merge(var.tags, {
    workload    = var.workload
    environment = var.environment
  })

  # One identity per workload component. The value is the Kubernetes service
  # account each identity is federated to, and the map is used for the
  # federated credential, the role assignments and the Key Vault grant, so a
  # subject cannot drift away from its permissions.
  workload_identities = {
    router            = "system:serviceaccount:ingest:router"
    extractor         = "system:serviceaccount:ingest:extractor"
    "failure-handler" = "system:serviceaccount:ingest:failure-handler"
    api               = "system:serviceaccount:ops:api"
    assistant         = "system:serviceaccount:ops:assistant"
  }

  # Read scopes for the operations group. Container-scoped wherever the
  # container name is fixed, account-scoped on the landing account because
  # `landing-<slug>` containers are created per partner.
  ops_read_scopes = var.ops_group_object_id == null ? {} : {
    landing   = azurerm_storage_account.landing.id
    raw       = azurerm_storage_container.raw.id
    extracted = azurerm_storage_container.extracted.id
  }

  # Service Bus grants, keyed "<identity>-<queue>-<send|receive>" so the address
  # says what is allowed. Queue scope rather than namespace scope: the router
  # has no business receiving from `pdf-extract`, and a compromised web UI
  # should not be able to drain the queue a worker is consuming.
  servicebus_grants = {
    # Router: intake on file-received (record RECEIVED only), release on
    # scan-results (clean = copy to `raw/`, malicious = quarantine/), plus
    # reprocess. Sends only the handoff to unzip.
    "router-file-received-receive" = { identity = "router", queue = "file-received", role = "Azure Service Bus Data Receiver" }
    "router-scan-results-receive"  = { identity = "router", queue = "scan-results", role = "Azure Service Bus Data Receiver" }
    "router-reprocess-receive"     = { identity = "router", queue = "reprocess", role = "Azure Service Bus Data Receiver" }
    "router-unzip-send"            = { identity = "router", queue = "unzip", role = "Azure Service Bus Data Sender" }

    # Extractor: consumes unzip/parse/pdf-extract, produces parse/pdf-extract.
    "extractor-unzip-receive"       = { identity = "extractor", queue = "unzip", role = "Azure Service Bus Data Receiver" }
    "extractor-parse-receive"       = { identity = "extractor", queue = "parse", role = "Azure Service Bus Data Receiver" }
    "extractor-pdf-extract-receive" = { identity = "extractor", queue = "pdf-extract", role = "Azure Service Bus Data Receiver" }
    "extractor-parse-send"          = { identity = "extractor", queue = "parse", role = "Azure Service Bus Data Sender" }
    "extractor-pdf-extract-send"    = { identity = "extractor", queue = "pdf-extract", role = "Azure Service Bus Data Sender" }

    # Failure handler: peeks every queue's dead-letter sub-queue to mark files
    # FAILED. Receive on all six queues and nothing else - no send, no
    # storage. Its own identity (not extractor) so the extraction workers do
    # not gain receive rights on file-received/reprocess, and a compromised
    # handler cannot read raw/ or write extracted/.
    "failure-handler-file-received-receive" = { identity = "failure-handler", queue = "file-received", role = "Azure Service Bus Data Receiver" }
    "failure-handler-scan-results-receive"  = { identity = "failure-handler", queue = "scan-results", role = "Azure Service Bus Data Receiver" }
    "failure-handler-unzip-receive"         = { identity = "failure-handler", queue = "unzip", role = "Azure Service Bus Data Receiver" }
    "failure-handler-parse-receive"         = { identity = "failure-handler", queue = "parse", role = "Azure Service Bus Data Receiver" }
    "failure-handler-pdf-extract-receive"   = { identity = "failure-handler", queue = "pdf-extract", role = "Azure Service Bus Data Receiver" }
    "failure-handler-reprocess-receive"     = { identity = "failure-handler", queue = "reprocess", role = "Azure Service Bus Data Receiver" }

    # Ops API: the only thing it may do is ask for a reprocess. It gets no
    # receive permission, because "read a queue" and "complete a message
    # someone else is working on" are the same permission in Service Bus. File
    # status for the UI comes from the database, not from queue depth.
    "api-reprocess-send" = { identity = "api", queue = "reprocess", role = "Azure Service Bus Data Sender" }
  }
}
